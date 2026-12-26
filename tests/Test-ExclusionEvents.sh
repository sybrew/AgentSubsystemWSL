#!/bin/bash
# Streamed by Test-ExclusionEvents.ps1. Never create files in the real WSL namespace.
set -Eeuo pipefail
trap 'printf "Failed at fixture line %s.\n" "$LINENO" >&2' ERR
[[ $$ == 1 && $EUID == 0 && $(findmnt -rn -o PROPAGATION -T /) == private ]]
export PATH=/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin

decode() {

	local record
	IFS= read -r record
	printf '%s' "$record" | base64 -d
}

echo private
source_dir=$(decode)
[[ $source_dir =~ ^[A-Za-z]:\\.+\\agentswsl-events-[a-f0-9]{32}\\share$ ]]
mount -t tmpfs -o mode=1777 tmpfs /tmp
mkdir /tmp/share
options="rw,nosuid,nodev,noatime,metadata,uid=$(id -u agent),gid=$(id -g agent),umask=022,fmask=011,case=off"
mount -t drvfs -o "$options" -- "$source_dir" /tmp/share

# Give this process private locks, receipts, masks, helpers and policy inputs.
mount -t tmpfs -o mode=755 tmpfs /run
mount -t tmpfs -o mode=755 tmpfs /usr/local/sbin
mount -t tmpfs -o mode=700 tmpfs /var/lib/agentswsl
mkdir -m 700 /tmp/policy
: >/tmp/policy/fstab
echo /tmp/share >/tmp/policy/agentswsl-hide-roots
echo '*.hidden' >/tmp/policy/agentswsl-hidden-globs

for policy in fstab agentswsl-hide-roots agentswsl-hidden-globs; do
	[[ -f /etc/$policy && ! -L /etc/$policy ]]
	mount --bind "/tmp/policy/$policy" "/etc/$policy"
done

scanner=/usr/local/sbin/agentswsl-hide-secrets
bridge=/usr/local/sbin/agentswsl-watch-exclusions
decode >"$scanner"
decode >"$bridge"
chmod 755 "$scanner" "$bridge"

# Avoid the real mount verification and PAM sessions. Only this fixture is in scope.
touch /usr/local/sbin/agentswsl-check-folders
cat >/usr/local/sbin/runuser <<'RUNUSER'
#!/bin/bash
[[ "$*" == '-u agent -- /usr/bin/python3 -I -B /usr/local/sbin/agentswsl-check-folders --pending' ]]
RUNUSER
cat >/usr/local/sbin/find <<'FIND'
#!/bin/bash
echo find >>/run/enumerations
exec /usr/bin/find "$@"
FIND
chmod 755 /usr/local/sbin/runuser /usr/local/sbin/find

watch() {
	decode | /usr/bin/python3 -IB "$bridge" >&2
}

agent() {
	setpriv --reuid=agent --regid=agent --init-groups -- "$@"
}

masked() {

	local item="${2:-/tmp/share}/$1" options flag
	mountpoint -q -- "$item"
	[[ "$item" -ef /var/lib/agentswsl/empty ]]
	options=$(findmnt -rn -M "$item" -o OPTIONS)

	for flag in ro nosuid nodev noexec; do
		[[ ,$options, == *,"$flag",* ]]
	done

	if agent test -r "$item"; then
		echo 'A masked file is readable by the agent.' >&2
		exit 1
	fi
	agent grep -Fxq sample /tmp/share/allowed.txt
}

watch
"$scanner"
[[ -s /run/enumerations ]]
baseline=$(wc -l </run/enumerations)
: >/run/enumerations
masked baseline.hidden
echo baseline
watch
masked host.hidden
masked renamed.HIDDEN
masked 'incoming tree/nested.hidden'
agent /bin/sh -c 'printf guest >/tmp/share/guest.hidden'
agent mv /tmp/share/guest.txt /tmp/share/guest-renamed.hidden
echo guest
watch
masked guest.hidden
masked guest-renamed.hidden
mount -o remount,bind,ro,nosuid,nodev,noexec -- /tmp/share
echo readonly
watch
masked readonly.hidden
[[ /tmp/share/folder.hidden -ef /var/lib/agentswsl/empty-dir ]]
if agent test -r /tmp/share/folder.hidden/inside.txt || agent test -w /tmp/share/allowed.txt; then exit 1; fi
echo idle
watch
[[ ! -s /run/enumerations ]]
start=$(date +%s%N)

for i in {1..5}; do
	"$scanner"
done
elapsed=$(( ($(date +%s%N) - start) / 1000000 ))
[[ ! -s /run/enumerations ]]
"$scanner" --check-ready
echo gap
watch
agent grep -Fxq missed /tmp/share/missed.hidden
"$scanner"
masked missed.hidden
recovery=$(wc -l </run/enumerations)
: >/run/enumerations
"$scanner"
[[ ! -s /run/enumerations ]]

# Simulate an absent tray by expiring only the private namespace's watchdog lease.
/usr/bin/python3 -IB - <<'PY'
import json
from pathlib import Path

lease = Path('/run/agentswsl-watch.json')
state = json.loads(lease.read_bytes())
state['expires'] = 0
lease.write_text(json.dumps(state))
PY
mount -o remount,bind,rw,nosuid,nodev,noexec -- /tmp/share
agent /bin/sh -c 'printf expired >/tmp/share/expired.hidden'
"$scanner"
masked expired.hidden
"$scanner" --check-ready
expired=$(wc -l </run/enumerations)
echo "counts $baseline $recovery $expired $elapsed"

# Exercise the real private socket, staging roots and response validation.
# The fixture keeps its own source path, policy, helper and receipt.
: >/run/enumerations
agent ln -s 'incoming tree' /tmp/share/guest-link
trap 'agent unlink /tmp/share/guest-link' EXIT
exec 4<&0
/usr/bin/python3 -IB -u "$bridge" --broker <&4 &
broker=$!
for i in {1..100}; do
	[[ -S /run/agentswsl-index/broker ]] && break
	sleep 0.05
done
[[ -S /run/agentswsl-index/broker ]]
folder=/run/agentswsl-add.fixture
mkdir -m 700 "$folder"

agent /usr/bin/python3 -IB - <<'PY'
from pathlib import Path

for group in range(4):
    folder = Path(f'/tmp/share/batch-{group}')
    folder.mkdir()
    for leaf in range(8):
        (folder / f'{leaf}.hidden').write_text('private')
PY

# Only instrument the scanner. The fixture still uses the real mount tool
# for each fresh DrvFS mount, and older kernels may need the same tool.
mkdir /tmp/tools
cat >/tmp/tools/mount <<'MOUNT'
#!/bin/bash
echo mount >>/run/external-mounts
exec /usr/bin/mount "$@"
MOUNT
chmod 755 /tmp/tools/mount

stage_batch() {
	PATH="/tmp/tools:$PATH" AGENTSWSL_SCAN_PROGRESS=1 AGENTSWSL_SCAN_READERS=2 "$scanner" --stage "$1" >/run/count
	[[ -s /run/count && ! -s /run/enumerations ]]
}

verify_batch() {
	/usr/bin/python3 -IB - "$1" <<'PY'
import os
import pwd
import sys
from pathlib import Path

target = Path(sys.argv[1])
state = Path('/var/lib/agentswsl')
entries = [f'batch-{group}/{leaf}.hidden' for group in range(4) for leaf in range(8)] + ['folder.hidden']
mounts = {}
for line in Path('/proc/self/mountinfo').read_text().splitlines():
    fields = line.split()
    mounts.setdefault(fields[4], []).append((fields[0], fields[5].split(',')))

for name in entries:
    path = target / name
    records = mounts.get(str(path), [])
    assert len(records) == 1, (name, records)
    mount_id, flags = records[0]
    assert {'ro', 'nosuid', 'nodev', 'noexec'}.issubset(flags), (name, flags)
    assert path.samefile(state / ('empty-dir' if name == 'folder.hidden' else 'empty'))
    print(name, mount_id)

# The private staging parent is mode 0700. Start inside the share so that
# a failure really tests the masks rather than the parent permissions.
os.chdir(target)
account = pwd.getpwnam('agent')
os.setgroups([])
os.setgid(account.pw_gid)
os.setuid(account.pw_uid)
assert Path('allowed.txt').read_text() == 'sample'
assert os.access('allowed.txt', os.W_OK)
for name in entries:
    assert not os.access(name, os.R_OK) and not os.access(name, os.W_OK), name
PY
}

for i in 1 2 3; do
	target="$folder/$i/share"
	mkdir -m 700 "$folder/$i" "$target"
	mount -t drvfs -o "$options" -- "$source_dir" "$target"
	[[ -L "$target/guest-link" && -L "$target/junction" ]]
	if (( i == 3 )); then agent touch /tmp/share/journal.hidden; fi
	stage_batch "$target"
	verify_batch "$target" >/run/mask-ids

	if (( i == 1 )); then
		# A duplicate delivery must neither replace nor stack existing masks.
		stage_batch "$target"
		verify_batch "$target" >/run/replayed-ids
		cmp /run/mask-ids /run/replayed-ids
	fi

	masked baseline.hidden "$target"
	masked 'incoming tree/nested.hidden' "$target"
	if (( i == 3 )); then masked journal.hidden "$target"; fi
done

# Simulate changes during a tray restart. The new listener has no event
# history. The journal must account for the missing subtree before idling.
agent mkdir -p /tmp/share/reconnected/nested
agent touch /tmp/share/reconnected/nested/late.hidden
before=$(cat /run/agentswsl-watch-covered)
echo '{"session":"cccccccccccccccccccccccccccccccc","roots":["/tmp/share"],"changes":[]}' |
	/usr/bin/python3 -IB "$bridge" >&2
"$scanner"
masked reconnected/nested/late.hidden
[[ $(cat /run/agentswsl-watch-covered) == "$before" && ! -s /run/enumerations ]]
"$scanner"
[[ ! -s /run/enumerations ]]

# A due audit still forces Windows to enumerate even with a healthy watch.
/usr/bin/python3 -IB -c 'import time; print(time.clock_gettime(time.CLOCK_BOOTTIME) - 21601)' >/run/agentswsl-watch-covered
"$scanner"
masked reconnected/nested/late.hidden
[[ ! -s /run/enumerations ]]
wait "$broker"
/usr/bin/python3 -IB - <<'PY'
import ctypes
import errno
from pathlib import Path

# With invalid descriptors these calls cannot mount anything. Distinguish
# unavailable kernel APIs from an unexpected return to per-file processes.
libc = ctypes.CDLL(None, use_errno=True)
for name, args in (('open_tree', (-1, b'', 0)), ('move_mount', (-1, b'', -1, b'', 0)),
                   ('mount_setattr', (-1, b'', 0, None, 0))):
    call = getattr(libc, name, None)
    if not call or (call(*args) == -1 and ctypes.get_errno() in (errno.ENOSYS, errno.EPERM)):
        break
else:
    assert not Path('/run/external-mounts').exists(), 'An indexed batch launched the mount program.'
PY
echo indexed
