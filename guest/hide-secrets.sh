#!/bin/bash
# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

# Check the declared mounts at boot. Only configured exclusions schedule further scans.
set -Eeuo pipefail
trap 'status=$?; printf "Secret masking failed at line %s (exit %s).\n" "$LINENO" "$status" >&2' ERR
umask 077
state=/var/lib/agentswsl
receipt=/run/agentswsl-mask-ready
reader=(find)
tick=(-true)

policy_signature() {
	sha256sum /etc/fstab /etc/agentswsl-hide-roots /etc/agentswsl-hidden-globs /usr/local/sbin/agentswsl-hide-secrets /usr/local/sbin/agentswsl-check-folders | sha256sum | cut -d' ' -f1
}

if [[ $# -eq 1 && "$1" == --signature ]]; then
	policy_signature
	exit 0
fi

if [[ $# -eq 1 && "$1" == --check-ready ]]; then
	if [[ -s "$receipt" && $(cat "$receipt") == "$(policy_signature)" ]]; then exit 0; fi
	exit 1
fi

if [[ $# -eq 0 ]]; then
	ready=$receipt
	exec 8>/run/agentswsl-refresh.lock
	flock -x 8
	exec 6>/run/agentswsl-scoped-refresh.lock
	flock -x 6
	exec 9>/run/agentswsl-mask.lock
	flock -x 9
elif [[ $# -eq 2 && "$1" == --stage && "$2" =~ ^/run/agentswsl-add\.[a-zA-Z0-9_-]+/[0-9]+/[a-zA-Z0-9._-]+$ ]]; then
	# The caller holds the publication lock and owns this private staging directory.
	parent=${2%/*}
	[[ $(realpath -- "$2") == "$2" && $(stat -c '%u:%a' -- "$parent") == 0:700 &&
	   $(stat -c '%u:%a' -- "${parent%/*}") == 0:700 ]]
	ready=
	roots=("$2")
	mapfile -t globs < /etc/agentswsl-hidden-globs
	# Only private staging opts into numeric progress. No entry names cross
	# this pipe, and every reader writes its matches to a separate file.
	if [[ ${AGENTSWSL_SCAN_PROGRESS:-} == 1 ]]; then
		# Flush small batches on slow shares without a write per file.
		reader=(stdbuf -o256 find)
		tick=(-printf .)
	fi
elif [[ $# -eq 2 && "$1" == --probe && "$2" == /run/agentswsl-probe.????????/approved-read ]]; then
	# A probe owns a separate mount. Waiting behind a full host tree scan adds
	# no protection and can delay a completed access change for many minutes.
	ready=
	roots=("$2")
	globs=(.agentswsl-probe-secret)
else
	echo "Unexpected mask arguments." >&2; exit 2
fi
scratch=

finish_mask() {

	local result=$?

	if [[ -n "$ready" && $result -ne 0 ]]; then
		flock -x 9
		rm -f -- "$ready"
	fi

	if [[ -n "$scratch" ]]; then rm -f -- "$scratch"/*; rmdir -- "$scratch"; fi
}
trap finish_mask EXIT
trap 'exit 143' TERM
trap 'exit 130' INT

if [[ -n "$ready" ]]; then
	signature=$(policy_signature)
	prechecked=

	if [[ ! -s "$ready" || $(cat "$ready") != "$signature" ]]; then rm -f -- "$ready"; fi
	if [[ ! -s "$ready" ]] && grep -q ',noauto 0 0$' /etc/fstab; then
		# The helper inherits the publication lock. It scans available shares
		# before exposing them, and returns their names for this pass only.
		prechecked=$(/usr/bin/python3 -IB /usr/local/sbin/agentswsl-live-folders boot-attach-locked)
	fi
	# Only reserved, root-owned mode-000 directories can be reported here.
	pending=$(runuser -u agent -- /usr/bin/python3 -I -B /usr/local/sbin/agentswsl-check-folders --pending)

	if [[ ! -s /etc/agentswsl-hidden-globs ]]; then
		scratch=$(mktemp -d /run/agentswsl-check.XXXXXXXX)
		printf '%s\n' "$signature" >"$scratch/receipt"
		mv -fT -- "$scratch/receipt" "$ready"
		exit 0
	fi
	mapfile -t roots < /etc/agentswsl-hide-roots
	mapfile -t globs < /etc/agentswsl-hidden-globs
	# A refresh of a verified policy can run alongside staging an additional
	# share. Its roots are fixed above; it must not replace the new receipt.
	if [[ -s "$ready" ]]; then flock -u 9; fi
fi

if [[ ! -e "$state/empty" ]]; then install -m 000 /dev/null "$state/empty"; fi

if [[ ! -d "$state/empty-dir" ]]; then install -d -m 000 "$state/empty-dir"; fi
scratch=$(mktemp -d /run/agentswsl-mask.XXXXXXXX)
matches=$scratch/matches
patterns=()

for glob in "${globs[@]}"; do
	[[ -n "$glob" ]] || continue

	if (( ${#patterns[@]} )); then patterns+=(-o); fi
	patterns+=(-iname "$glob")
done

collect_matches() {

	local root=$1 record child index=0 device pid failed=0
	local -a pids=()
	local -a selection=('(' "${patterns[@]}" ')' -prune)
	# A protected root itself is covered as one entry.
	"${reader[@]}" "$root" -maxdepth 0 "${selection[@]}" -fprint0 "$matches" "${tick[@]}"

	if [[ -s "$matches" ]]; then return; fi

	# Partition independent subtrees across four DrvFS directory readers. Each
	# find writes to a private file, keeping even long or unusual names intact.
	# Preserve -xdev at the partition boundary as well as within each subtree.
	device=$(stat -c %d -- "$root")
	# Count a directory passed to a subtree reader there, exactly once.
	"${reader[@]}" "$root" -mindepth 1 -maxdepth 1 "${selection[@]}" -fprint0 "$scratch/direct" "${tick[@]}" -o \
		-type d -fprintf "$scratch/children" '%D %p\0' -o "${tick[@]}"

	for index in 0 1 2 3; do : >"$scratch/roots.$index"; done
	index=0

	while IFS= read -r -d '' record; do
		[[ ${record%% *} == "$device" ]] || continue
		child=${record#* }
		printf '%s\0' "$child" >>"$scratch/roots.$index"
		index=$(( (index + 1) % 4 ))
	done <"$scratch/children"

	for index in 0 1 2 3; do
		"${reader[@]}" -files0-from "$scratch/roots.$index" -xdev "${tick[@]}" "${selection[@]}" -fprint0 "$scratch/out.$index" &
		pids+=("$!")
	done

	for pid in "${pids[@]}"; do wait "$pid" || failed=1; done

	if (( failed )); then echo 'Could not enumerate every approved subtree.' >&2; return 1; fi
	cat "$scratch/direct" "$scratch"/out.[0-3] >"$matches"
}

for root in "${roots[@]}"; do
	if [[ -n "$ready" ]]; then
		if grep -Fxq -- "$root" <<<"$pending" || grep -Fxq -- "$root" <<<"$prechecked"; then continue; fi
		key=$(printf '%s' "$root" | sha256sum | cut -d' ' -f1)
		exec 7>"/run/agentswsl-scan-$key.lock"
		flock -s 7
		# A live removal can finish while this refresh is checking a
		# different root. Only enumerate paths still in the active policy.
		if ! grep -Fxq -- "$root" /etc/agentswsl-hide-roots; then
			exec 7>&-
			continue
		fi
	fi
	mountpoint -q -- "$root" || { echo "An approved host folder failed to mount." >&2; exit 1; }

	(( ${#patterns[@]} )) || continue
	collect_matches "$root"

	while IFS= read -r -d '' target; do
		if [[ -L "$target" ]]; then echo "A protected name resolves to a symbolic link." >&2; exit 1; fi
		cover="$state/empty"
		[[ ! -d "$target" ]] || cover="$state/empty-dir"

		if mountpoint -q -- "$target"; then
			[[ "$target" -ef "$cover" ]] || { echo "A protected path has an unexpected mount." >&2; exit 1; }
		else
			mount --bind "$cover" "$target"
		fi
		mount -o remount,bind,ro,nosuid,nodev,noexec -- "$target"
	done < "$matches"
	if [[ -n "$ready" ]]; then exec 7>&-; fi
done

if [[ -n "$ready" ]]; then
	flock -x 9
	if [[ $(policy_signature) != "$signature" ]]; then exit 0; fi
	printf '%s\n' "$signature" >"$scratch/receipt"
	mv -fT -- "$scratch/receipt" "$ready"
fi
