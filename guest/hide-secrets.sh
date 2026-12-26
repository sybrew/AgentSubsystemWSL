#!/bin/bash
# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

# Check the declared mounts at boot. Only configured exclusions schedule further scans.
set -Eeuo pipefail
trap 'status=$?; printf "Secret masking failed at line %s (exit %s).\n" "$LINENO" "$status" >&2' ERR
umask 077
state=/var/lib/agentswsl
receipt=/run/agentswsl-mask-ready
watch=/usr/local/sbin/agentswsl-watch-exclusions
epoch=-
reader=(find)
tick=(-true)
stage_limit=
index_mode=

policy_signature() {

	local -a files=(/etc/fstab /etc/agentswsl-hide-roots /etc/agentswsl-hidden-globs
		/usr/local/sbin/agentswsl-hide-secrets /usr/local/sbin/agentswsl-check-folders)

	# Live folder upgrades can precede installation of the watch helper.
	if [[ -f "$watch" ]]; then files+=("$watch"); fi
	sha256sum "${files[@]}" | sha256sum | cut -d' ' -f1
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
	# Force a full audit unless a live listener can cover journal replay.
	index_mode=--index-fresh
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
	index_mode=--index
	mapfile -t globs < /etc/agentswsl-hidden-globs
	stage_limit=${AGENTSWSL_BOOT_READERS:-}

	# Only private staging opts into numeric progress. No entry names cross
	# this pipe, and every reader writes its matches to a separate file.
	if [[ ${AGENTSWSL_SCAN_PROGRESS:-} == 1 ]]; then
		index_mode=--index-progress
		stage_limit=${stage_limit:-${AGENTSWSL_SCAN_READERS:-}}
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
	if [[ ! -s "$ready" ]]; then index_mode=--index; fi

	# Record coverage before private staging starts. A listener that joins
	# mid-scan needs a catch-up pass for changes made before it attached.
	if [[ ! -s "$ready" && -f "$watch" && -s /etc/agentswsl-hidden-globs ]]; then
		epoch=$(/usr/bin/python3 -IB "$watch" --begin "$signature" </dev/null) || epoch=-
		epoch=${epoch#replay:}
	fi

	if [[ ! -s "$ready" ]] && grep -q ',noauto 0 0$' /etc/fstab; then
		# The helper inherits the publication lock. It scans available shares
		# before exposing them, and returns their names for this pass only.
		prechecked=$(AGENTSWSL_BOOT_SIGNATURE="$signature" /usr/bin/python3 -IB /usr/local/sbin/agentswsl-live-folders boot-attach-locked)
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
	if [[ -s "$ready" ]]; then
		flock -u 9

		# The timer still verifies the actual mounts. Skip tree enumeration
		# only with an uninterrupted, reconciled Windows listener.
		if [[ -f "$watch" && -z "$prechecked" ]]; then
			epoch=$(/usr/bin/python3 -IB "$watch" --begin "$signature" <<<"$pending") || epoch=-
			if [[ "$epoch" == current ]]; then exit 0; fi
			# Each index must still prove continuity, including after a
			# listener change. A bare epoch requires fresh enumeration.
			if [[ "$epoch" =~ ^replay:[0-9a-f]{32}$ ]]; then
				epoch=${epoch#replay:}
				index_mode=--index
			fi
		fi
	fi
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

reader_limit() {

	# Live additions and startup allocate a separate budget to each private scan.
	if [[ -n "$stage_limit" ]]; then
		[[ $stage_limit =~ ^([1-9]|1[0-6])$ ]] || return 1
		echo "$stage_limit"
		return
	fi

	# Boot and returning drives scan one folder at a time. Keep periodic
	# refreshes at their previous ceiling. nproc always reports at least one.
	local count limit=16
	if [[ -n "$ready" && -s "$ready" ]]; then limit=4; fi
	count=$(nproc --ignore=2)
	echo "$(( count < limit ? count : limit ))"
}

collect_matches() {

	local root=$1 readers
	local -a selection=('(' "${patterns[@]}" ')' -prune)
	# A protected root itself is covered as one entry.
	root_match=
	"${reader[@]}" "$root" -maxdepth 0 "${selection[@]}" -fprint0 "$matches" "${tick[@]}"

	if [[ -s "$matches" ]]; then
		root_match=1
		return
	fi

	readers=$(reader_limit)

	# With no other readers, find can walk the entire tree in one pass.
	if (( readers == 1 )); then
		printf '%s\0' "$root" >"$scratch/roots.00"
		"${reader[@]}" -files0-from "$scratch/roots.00" -mindepth 1 -xdev \
			"${tick[@]}" "${selection[@]}" -fprint0 "$matches"
		return
	fi

	# Keep find's native name matching, pruning and progress output. A reader
	# returns child directories to the pool instead of owning a whole subtree.
	/usr/bin/python3 -IB - "$root" "$scratch" "$readers" "${reader[@]}" -files0-from \
		-mindepth 1 -maxdepth 1 -xdev "${tick[@]}" '(' "${selection[@]}" <<'PY'
import os
import shutil
import subprocess
import sys
from concurrent.futures import FIRST_COMPLETED, ThreadPoolExecutor, wait
from pathlib import Path

root, scratch, limit, *command = sys.argv[1:]
readers = int(limit)
device = str(os.stat(root).st_dev).encode() + b' '
split = command.index('-files0-from') + 1
slots = [Path(scratch) / f'roots.{i:02d}' for i in range(readers)]
pending = [os.fsencode(root)]
running = {}
size = 1


def scan(slot, paths):
    slot.write_bytes(b'\0'.join(paths) + b'\0')
    hits = Path(str(slot) + '.hits')
    children = Path(str(slot) + '.dirs')
    subprocess.run([*command[:split], slot, *command[split:], '-fprint0', hits,
                    '-o', '-type', 'd', '-fprintf', children, r'%D %p\0', ')'], check=True)

    return hits, children


try:
    with ThreadPoolExecutor(max_workers=readers) as pool, open(Path(scratch) / 'matches', 'wb') as matches:
        while pending or running:
            while pending and slots:
                slot = slots.pop()
                running[pool.submit(scan, slot, pending[-size:])] = slot
                del pending[-size:]

            queued = len(pending)
            finished, _ = wait(running, return_when=FIRST_COMPLETED)

            for future in finished:
                hits, children = future.result()

                with hits.open('rb') as stream:
                    shutil.copyfileobj(stream, matches)

                # Preserve -xdev across batches. Keep names as bytes, including
                # whitespace and newlines, and never write them to stdout.
                for entry in children.read_bytes().split(b'\0'):
                    if entry.startswith(device):
                        pending.append(entry[len(device):])
                slots.append(running.pop(future))

            # Share new work with busy readers as they finish. Keep batches
            # intact while draining a wide level to avoid a tail of tiny jobs.
            if len(pending) > queued:
                size = max(1, min(64, len(pending) // readers))
except (OSError, subprocess.CalledProcessError):
    sys.exit('Could not enumerate every approved subtree.')
PY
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
	# Probes always run their own synthetic policy. A missing broker, stale
	# reply or unsupported mount falls back to the existing Linux walk.
	if [[ -n "$index_mode" && -f "$watch" ]]; then
		if /usr/bin/python3 -IB "$watch" "$index_mode" "$root" "${stage_limit:-0}" 2>/dev/null; then
			if [[ -n "$ready" ]]; then exec 7>&-; fi
			continue
		elif [[ $? == 78 ]]; then
			echo "Could not verify the exclusion masks." >&2
			exit 1
		fi
	fi
	collect_matches "$root"

	# Reuse descriptor-based masking after guest discovery. A previous watch
	# helper returns 2 for unknown modes. Never retry a failed mask by path.
	if [[ -n "$index_mode" && -f "$watch" && -s "$matches" && -z "$root_match" ]]; then
		if /usr/bin/python3 -IB "$watch" --mask-list "$root" "${stage_limit:-0}" < "$matches"; then
			if [[ -n "$ready" ]]; then exec 7>&-; fi
			continue
		elif [[ $? != 2 ]]; then
			exit 1
		fi
	fi

	if [[ -n "$ready" ]]; then
		exec 5>/run/agentswsl-cover.lock
		flock -x 5
	fi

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
	if [[ -n "$ready" ]]; then exec 5>&- 7>&-; fi
done

if [[ -n "$ready" ]]; then
	flock -x 9
	if [[ $(policy_signature) != "$signature" ]]; then exit 0; fi
	printf '%s\n' "$signature" >"$scratch/receipt"
	mv -fT -- "$scratch/receipt" "$ready"

	if [[ "$epoch" =~ ^[0-9a-f]{32}$ ]]; then
		/usr/bin/python3 -IB "$watch" --finish "$signature" "$epoch" "$index_mode" <<<"$pending" || :
	fi
fi
