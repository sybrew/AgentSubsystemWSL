#!/bin/bash
# Run as root inside a disposable WSL distro with two writable Windows fixtures.
set -Eeuo pipefail
[[ ${WSL_DISTRO_NAME:-} == agentswsl-test-* && $(id -u) == 0 ]] || {
	echo 'A disposable agentswsl-test-* distro is required.' >&2
	exit 2
}
if [[ $# == 1 || ( $# == 2 && ( $1 == --remove* || $1 == --access* ) ) ]]; then
	exec unshare --mount --pid --fork --mount-proc --propagation private /bin/bash "$0" --isolated "$@"
fi
[[ $1 == --isolated && $$ == 1 ]]
shift
mode=add
if [[ $# == 2 ]]; then
	[[ $1 =~ ^--(remove(-busy|-copy|-service|-masked)?|access(-busy)?)$ ]]
	mode=${1#--}
	shift
fi
[[ $# == 1 && $1 =~ ^[A-Za-z]:\\.+ ]]
fixture=${1%\\}
source_dir=$(cd "$(dirname "$0")/../guest" && pwd)
scratch=$(mktemp -d /run/agentswsl-test.XXXXXXXX)
probe=${scratch##*.}
old=/work/old
new=/work/new
install -d -m 700 /var/lib/agentswsl "$scratch/writer" "$scratch/bin"
mount -t tmpfs -o mode=0700 tmpfs /var/lib/agentswsl

# The production verifier checks the entire Windows mount allowlist. Remove
# inherited drive mounts in this test's private namespace before exercising it.
while IFS= read -r target; do
	umount -l -- "$target"
done < <(python3 - <<'PY'
import re
from pathlib import Path
mounts = []
for line in Path('/proc/self/mountinfo').read_text().splitlines():
    fields = line.split()
    kind, _, options = fields[fields.index('-') + 1:][:3]
    if kind == 'drvfs' or (kind == '9p' and 'aname=drvfs' in options):
        mounts.append(re.sub(r'\\([0-7]{3})', lambda m: chr(int(m[1], 8)), fields[4]))
print('\n'.join(sorted(mounts, key=len, reverse=True)), end='\n' if mounts else '')
PY
)

# Production reserves directories under /work on the distro filesystem.
# A separate mount at /work would make every new target overlap that mount.
if [[ -L /work ]] || mountpoint -q /work; then
	echo 'Use a disposable distro with an unmounted /work directory.' >&2
	exit 2
fi
install -d -m 755 /work
install -d -m 755 "$old"
owner=$(tr -d '-' </proc/sys/kernel/random/uuid)
guest() { /bin/bash "$source_dir/provision-guest.sh" "$@"; }
guest claim "$owner"
install -m 755 "$source_dir/hide-secrets.sh" /usr/local/sbin/agentswsl-hide-secrets
install -m 755 "$source_dir/check-folders.py" /usr/local/sbin/agentswsl-check-folders
scanner=/usr/local/sbin/agentswsl-hide-secrets
options="nosuid,nodev,noatime,metadata,uid=$(id -u agent),gid=$(id -g agent),umask=022,fmask=011,case=off"
old_source="$fixture\\old"
new_source="$fixture\\new"
if [[ $mode != add ]]; then
	child=$probe
	# DrvFS escapes spaces in the mount source and prints them literally in
	# the attachment options. Exercise both representations of the same path.
	if [[ $mode == access* ]]; then child="$probe sample Ω"; fi
	mount -t drvfs -o "rw,$options" -- "$new_source" "$scratch/writer"
	mkdir -- "$scratch/writer/$child"
	if [[ $mode == access* ]]; then chown "$(id -u agent):$(id -g agent)" "$scratch/writer/$child"; fi
	umount -- "$scratch/writer"
	new_source+="\\$child"
fi
fstab_row() {
	local source=$1
	source=${source//\\/\\134}
	source=${source// /\\040}
	printf '%s %s drvfs ro,%s 0 0\n' "$source" "$2" "$options"
}
for source in "$old_source" "$new_source"; do
	mount -t drvfs -o "rw,$options" -- "$source" "$scratch/writer"
	(set -C; printf 'public\n' >"$scratch/writer/$probe.txt")
	if [[ $mode == access* && $source == "$new_source" ]]; then
		chown "$(id -u agent):$(id -g agent)" "$scratch/writer/$probe.txt"
	fi
	if [[ $source == "$old_source" || $mode == add || $mode == remove-masked || $mode == access* ]]; then
		(set -C; printf 'private\n' >"$scratch/writer/$probe.hidden")
	fi
	umount -- "$scratch/writer"
done
fstab_row "$old_source" "$old" >"$scratch/old-table"
cp -- "$scratch/old-table" "$scratch/new-table"
fstab_row "$new_source" "$new" >>"$scratch/new-table"
cp -- "$scratch/old-table" /etc/fstab
printf '%s\n' "$old" >/etc/agentswsl-hide-roots
printf '%s\n' '*.hidden' >/etc/agentswsl-hidden-globs
chmod 644 /etc/fstab /etc/agentswsl-hide-roots /etc/agentswsl-hidden-globs
mount "$old"
if [[ $mode != add ]]; then
	install -d -m 755 "$new"
	cp -- "$scratch/new-table" /etc/fstab
	printf '%s\n' "$old" "$new" >/etc/agentswsl-hide-roots
	mount "$new"
fi
"$scanner"
"$scanner" --check-ready
guest begin "$owner"

# Pause find at the first staged enumeration. The already-running agent
# verifies both sides of publication from its original process and namespace.
cat >"$scratch/bin/find" <<'FIND'
#!/bin/bash
set -eu
printf '%s\n' "$1" >>"$TRACE/roots"
if [[ ( $1 == /run/agentswsl-add.* || $1 == "${PAUSE_ROOT:-}" ) && ! -e $TRACE/continue ]]; then
	touch "$TRACE/enumerating"
	for (( n=0; n<300; n++ )); do
		[[ ! -e $TRACE/continue ]] || break
		sleep .1
	done
	test -e "$TRACE/continue"
fi
exec /usr/bin/find "$@"
FIND
chmod 755 "$scratch/bin/find"
signals=$(mktemp -d /run/agentswsl-signals.XXXXXXXX)
chown agent "$signals"
wait_file() {
	for (( i=0; i<300; i++ )); do
		[[ ! -e $1 ]] || return 0
		sleep .1
	done
	echo "Timed out waiting for ${1##*/}." >&2
	return 1
}
encode() { printf '%s' "$1" | base64 -w0; }

if [[ $mode == access* ]]; then
	# The target starts read-only with a real filename exclusion. An agent
	# already working there observes both changes through the same mount.
	sed "\| $new drvfs ro,|s/ drvfs ro,/ drvfs rw,/" "$scratch/new-table" >"$scratch/writable-table"
	roots=$(printf '%s\n%s' "$old" "$new" | base64 -w0)
	change_access() {
		guest live-access "$owner" \
			"$(base64 -w0 "$1")" "$(base64 -w0 "$2")" "$roots" "$roots" "$(encode '*.hidden')" \
			"$(base64 -w0 "$source_dir/hide-secrets.sh")" "$(base64 -w0 "$source_dir/check-folders.py")" \
			"$(base64 -w0 "$source_dir/live-folders.py")"
	}
	runuser -u agent -- /bin/bash -euc '
		cd "$1"
		exec 3<"$2.txt"
		[[ ! -w "$2.txt" && ! -r "$2.hidden" ]]
		touch "$3/started"
		until [[ -e "$3/writable" ]]; do sleep .05; done
		printf changed >>"$2.txt"
		[[ ! -r "$2.hidden" ]]
		if [[ $4 == access-busy ]]; then exec 4>>"$2.txt"; fi
		touch "$3/changed"
		until [[ -e "$3/done" ]]; do sleep .05; done
		read -r original <&3
		[[ $original == public && ! -r "$2.hidden" ]]
		if [[ $4 == access ]]; then
			if (printf unexpected >>"$2.txt") 2>/dev/null; then exit 1; fi
		fi
	' _ "$new" "$probe" "$signals" "$mode" &
	observer=$!
	wait_file "$signals/started"
	change_access "$scratch/new-table" "$scratch/writable-table"
	guest commit "$owner"
	"$scanner" --check-ready
	touch "$signals/writable"
	wait_file "$signals/changed"
	guest begin "$owner"
	status=0
	change_access "$scratch/writable-table" "$scratch/new-table" || status=$?
	if [[ $mode == access-busy ]]; then
		[[ $status == 77 ]]
	else
		[[ $status == 0 ]]
		guest commit "$owner"
		"$scanner" --check-ready
		cmp "$scratch/new-table" /etc/fstab
	fi
	runuser -u agent -- test ! -w "$old/$probe.txt"
	runuser -u agent -- test ! -r "$old/$probe.hidden"
	touch "$signals/done"
	wait "$observer"
	printf 'PASS: %s with the original agent session and filename exclusions.\n' "$mode"
	exit 0
fi

if [[ $mode != add ]]; then
	holder=()
	read_path=$old
	if [[ $mode == remove-copy || $mode == remove-service ]]; then holder=(unshare --mount --propagation private); fi
	if [[ $mode == remove-copy ]]; then read_path=$new; fi
	"${holder[@]}" runuser -u agent -- /bin/bash -euc '
		cd "$1"
		if [[ $4 == remove-busy ]]; then exec 3<"$5/$2.txt"; fi
		test "$(cat "$2.txt")" = public
		touch "$3/started"
		until [[ -e $3/done ]]; do sleep .05; done
		test "$(cat "$2.txt")" = public
		if [[ $4 == remove-busy ]]; then read -r contents <&3; test "$contents" = public; fi
		if [[ $4 == remove-service ]]; then test ! -e "$5/$2.txt"; fi
	' _ "$read_path" "$probe" "$signals" "$mode" "$new" &
	observer=$!
	wait_file "$signals/started"
	if [[ $mode == remove || $mode == remove-service ]]; then
		PAUSE_ROOT=$old TRACE="$scratch" PATH="$scratch/bin:$PATH" "$scanner" &
		refresh=$!
		wait_file "$scratch/enumerating"
	fi

	status=0
	guest live-remove "$owner" \
		"$(base64 -w0 "$scratch/new-table")" "$(base64 -w0 "$scratch/old-table")" \
		"$(printf '%s\n%s' "$old" "$new" | base64 -w0)" "$(encode "$old")" "$(encode '*.hidden')" \
		"$(base64 -w0 "$source_dir/hide-secrets.sh")" "$(base64 -w0 "$source_dir/check-folders.py")" \
		"$(base64 -w0 "$source_dir/live-folders.py")" || status=$?
	if [[ $mode == remove || $mode == remove-service ]]; then
		[[ $status == 0 ]]
		"$scanner" --check-ready
		cmp "$scratch/old-table" /etc/fstab
		runuser -u agent -- test ! -e "$new/$probe.txt"
		runuser -u agent -- test ! -r "$old/$probe.hidden"
		touch "$scratch/continue"
		wait "$refresh"
		"$scanner" --check-ready
		if grep -Fxq -- "$new" "$scratch/roots"; then echo 'The refresh scanned a removed folder.' >&2; exit 1; fi
	else
		[[ $status == 77 && ! -s /run/agentswsl-mask-ready ]]
		if [[ $mode == remove-masked ]]; then runuser -u agent -- test ! -r "$new/$probe.hidden"; fi
		if [[ $mode == remove-copy ]]; then runuser -u agent -- test ! -e "$new/$probe.txt"; fi
	fi
	touch "$signals/done"
	wait "$observer"
	if [[ $mode == remove ]]; then
		rollback_status=0
		guest rollback-live "$owner" "$(base64 -w0 "$source_dir/live-folders.py")" || rollback_status=$?
		[[ $rollback_status == 75 && ! -s /run/agentswsl-mask-ready ]]
		cmp "$scratch/new-table" /etc/fstab
	fi
	printf 'PASS: %s with a pre-existing agent session, guest exit %s.\n' "$mode" "$status"
	exit 0
fi

runuser -u agent -- /bin/bash -euc '
	old=$1; new=$2; name=$3; signals=$4
	test "$(cat "$old/$name.txt")" = public
	[[ ! -r $old/$name.hidden ]]
	touch "$signals/started"
	until [[ -e $signals/check ]]; do sleep .05; done
	[[ ! -r $new/$name.txt && ! -r $new/$name.hidden ]]
	touch "$signals/checked"
	until [[ -e $signals/published ]]; do sleep .05; done
	test "$(cat "$new/$name.txt")" = public
	[[ ! -r $new/$name.hidden && ! -w $new/$name.txt && ! -w $old/$name.txt ]]
	test "$(cat "$old/$name.txt")" = public
' _ "$old" "$new" "$probe" "$signals" &
observer=$!
invoke_add() {
	guest live-add "$owner" \
		"$(base64 -w0 "$scratch/old-table")" "$(base64 -w0 "$scratch/new-table")" \
		"$(encode "$old")" "$(printf '%s\n%s' "$old" "$new" | base64 -w0)" "$(encode '*.hidden')" \
		"$(base64 -w0 "$source_dir/hide-secrets.sh")" "$(base64 -w0 "$source_dir/check-folders.py")" \
		"$(base64 -w0 "$source_dir/live-folders.py")"
}

# A verified, incompatible helper can be repaired with operator approval.
# A stale receipt for the same bytes must never offer that recovery shortcut.
printf '\n# Fixture from an incompatible release.\n' >>"$scanner"
status=0
invoke_add 2>"$scratch/stale-error" || status=$?
[[ $status == 1 ]]
"$scanner" --signature >/run/agentswsl-mask-ready
status=0
invoke_add 2>"$scratch/upgrade-error" || status=$?
[[ $status == 76 && ! -e /var/lib/agentswsl/mount-transaction/live-add.json ]]
install -m 755 "$source_dir/hide-secrets.sh" "$scanner"
"$scanner" --signature >/run/agentswsl-mask-ready

wait_file "$signals/started"
start=$(date +%s%N)
TRACE="$scratch" PATH="$scratch/bin:$PATH" invoke_add &
worker=$!
wait_file "$scratch/enumerating"
touch "$signals/check"
wait_file "$signals/checked"
touch "$scratch/continue"
wait "$worker"
touch "$signals/published"
wait "$observer"
"$scanner" --check-ready
runuser -u agent -- /usr/bin/python3 -I -B /usr/local/sbin/agentswsl-check-folders
cmp "$scratch/new-table" /etc/fstab
grep -qE '^/run/agentswsl-add\.[^/]+/0/new$' "$scratch/roots"
if grep -Fqx -- "$old" "$scratch/roots"; then echo 'The previous folder was scanned.' >&2; exit 1; fi
elapsed=$(( ( $(date +%s%N) - start ) / 1000000 ))

# Simulate an interrupted host verification after successful publication.
# Revoke new opens immediately and keep the recovery journal for a restart.
status=0
guest rollback-live "$owner" "$(base64 -w0 "$source_dir/live-folders.py")" || status=$?
[[ $status == 75 && -d /var/lib/agentswsl/mount-transaction && ! -s /run/agentswsl-mask-ready ]]
mountpoint -q -- /run/agentswsl-mask-ready
if "$scanner" --check-ready; then echo 'The pending restart allowed a new launch.' >&2; exit 1; fi
cmp "$scratch/old-table" /etc/fstab
if mountpoint -q -- "$new"; then echo 'The newly published mount remained exposed.' >&2; exit 1; fi
runuser -u agent -- test -r "$old/$probe.txt"
printf 'PASS: existing agent process; private staging; read-only access and exclusions; rollback detached new mount; previous roots scanned: 0; new roots scanned: 1; %d ms including test synchronization.\n' "$elapsed"
