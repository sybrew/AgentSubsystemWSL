#!/bin/bash
# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

# Windows starts one server per ProxyCommand. Only the SSH protocol goes to stdout.
set -euo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C
umask 077
cd /
state=/var/lib/agentswsl
identity=$state/native-ssh
config=$identity/sshd_config
hostkey=$identity/ssh_host_ed25519_key
public=/etc/agentswsl-native-ssh
authorized=$public/authorized_keys
workspace=Antigravity
scanner=/usr/local/sbin/agentswsl-hide-secrets

fail() { printf 'AgentSubSystem SSH: %s\n' "$*" >&2; exit 1; }

select_client() {
	case $1 in
		antigravity) ;; # Keep the original profile, authority and workspace in place.
		grok-build|codex|vscode|claude|t3)
			authorized=$public/authorized_keys.$1
			config=$identity/sshd_config.$1
			workspace=Workspace
			;;
		*) fail 'Unknown SSH launcher.' ;;
	esac
}

check_owner() {
	[[ $EUID == 0 && $1 =~ ^[0-9a-f]{32}$ && ! -L $state && -d $state &&
	   $(stat -c '%u:%a' "$state") == 0:700 && ! -L $state/owner && -f $state/owner &&
	   $(stat -c '%u:%a' "$state/owner") == 0:600 && $(cat "$state/owner") == "$1" ]] ||
		fail 'Managed distribution identity does not match.'
}

check_directory() {

	local directory=$1
	[[ -d $directory && ! -L $directory && $(stat -c %u "$directory") == 0 &&
	   $((8#$(stat -c %a "$directory") & 0022)) == 0 ]] || fail "Unsafe directory: $directory"
}

prepare_privsep() {

	# Ubuntu's OpenSSH requires this account and an empty /run/sshd chroot even in inetd mode.
	if ! getent passwd sshd >/dev/null; then
		useradd --system --no-create-home --no-user-group --gid nogroup --home-dir /run/sshd --shell /usr/sbin/nologin sshd
	fi
	local uid shell
	uid=$(id -u sshd)
	shell=$(getent passwd sshd | cut -d: -f7)
	[[ $uid != 0 && $uid != "$(id -u agent)" && $uid -lt 1000 &&
	   ( $shell == /usr/sbin/nologin || $shell == /sbin/nologin || $shell == /bin/false ) ]] ||
		fail 'Unexpected OpenSSH privilege-separation account.'
}

prepare_runtime() {

	check_directory /run

	if [[ ! -e /run/sshd && ! -L /run/sshd ]]; then mkdir -m 755 -- /run/sshd || [[ -d /run/sshd ]]; fi
	check_directory /run/sshd
}

download_server() {

	local target=$1 archive_key=/usr/share/keyrings/ubuntu-archive-keyring.gpg
	local codename arch
	local -a libs
	codename=$(. /etc/os-release && printf '%s:%s' "$ID" "$VERSION_CODENAME")
	arch=$(dpkg --print-architecture)
	[[ $codename == ubuntu:noble && $arch == amd64 && -s $archive_key ]] ||
		fail 'Private server packages require Ubuntu 24.04 x64 with the Ubuntu archive keyring.'
	mkdir -p "$target/lists/partial" "$target/cache" "$target/packages"
	local mirror

	for mirror in 'archive.ubuntu.com/ubuntu noble' 'archive.ubuntu.com/ubuntu noble-updates' 'security.ubuntu.com/ubuntu noble-security'; do
		printf 'deb [arch=amd64 signed-by=%s] https://%s main\n' "$archive_key" "$mirror"
	done > "$target/sources.list"
	# Do not run any system-wide apt update hooks for these isolated lists.
	printf 'Dir::Etc::parts "-";\nDir::Etc::main "-";\n' > "$target/apt.conf"
	local -a apt=(apt-get -o "Dir::Etc::sourcelist=$target/sources.list" -o 'Dir::Etc::sourceparts=-'
		-o "Dir::State::lists=$target/lists" -o "Dir::Cache=$target/cache" -o 'Dir::Cache::pkgcache='
		-o 'Dir::Cache::srcpkgcache=' -o 'APT::Get::List-Cleanup=false' -o 'Acquire::Languages=none'
		-o 'APT::Update::Error-Mode=any' -o 'Acquire::Retries=2' -o 'Acquire::https::Timeout=30'
		-o 'Acquire::AllowInsecureRepositories=false' -o 'APT::Get::AllowUnauthenticated=false'
		-o 'Acquire::AllowDowngradeToInsecureRepositories=false' -o 'APT::Sandbox::User=root')
	# A private index avoids stale host lists and verifies Release signatures and package hashes.
	# Do not run package maintainer scripts, start a service, or import distro-wide SSH config.
	APT_CONFIG="$target/apt.conf" "${apt[@]}" update >&2

	(cd "$target/packages" && APT_CONFIG="$target/apt.conf" "${apt[@]}" download openssh-server libwrap0) >&2
	dpkg-deb -x "$target"/packages/openssh-server_*.deb "$target/sshd-package"
	dpkg-deb -x "$target"/packages/libwrap0_*.deb "$target/wrap-package"
	mapfile -t libs < <(find "$target/wrap-package" -type f -name 'libwrap.so.0.*')
	[[ ${#libs[@]} == 1 ]] || fail 'Unexpected Ubuntu libwrap package contents.'
	install -m 0755 "$target/sshd-package/usr/sbin/sshd" "$target/sshd"
	install -m 0644 "${libs[0]}" "$target/libwrap.so.0"
}

write_config() {
	cat > "$1" <<EOF
ListenAddress 127.0.0.1
HostKey $hostkey
HostKeyAlgorithms ssh-ed25519
AllowUsers agent
PubkeyAuthentication yes
PubkeyAcceptedAlgorithms ssh-ed25519
AuthenticationMethods publickey
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitEmptyPasswords no
PermitRootLogin no
UsePAM yes
AuthorizedKeysFile $authorized
StrictModes yes
AllowAgentForwarding no
X11Forwarding no
PermitTunnel no
PermitUserEnvironment no
PermitUserRC no
AllowTcpForwarding local
AllowStreamLocalForwarding no
PermitOpen localhost:* 127.0.0.1:* [::1]:*
PermitListen none
GatewayPorts no
UseDNS no
PrintMotd no
Subsystem sftp internal-sftp
EOF

	# Apply the T3 privacy defaults only to this launcher's SSH sessions.
	if [[ $authorized == "$public/authorized_keys.t3" ]]; then
		printf '%s\n' 'SetEnv T3CODE_TELEMETRY_ENABLED=false T3CODE_OTEL_SDK_DISABLED=1 DO_NOT_TRACK=1 OTEL_SDK_DISABLED=true' >> "$1"
	fi
}

check_agent_workspace() {
	# Run every operation on agent-writable paths as that user, including directory creation.
	runuser -u agent -- /usr/bin/python3 -I -B - "$1" "$workspace" <<'PY'
import os
import pwd
import sys

uid = os.geteuid()
if uid == 0 or pwd.getpwuid(uid).pw_dir != "/home/agent":
    raise SystemExit("Unexpected agent account.")
flags = os.O_DIRECTORY | os.O_NOFOLLOW
home = os.open("/home/agent", flags)
if os.fstat(home).st_uid != uid:
    raise SystemExit("Unexpected agent home ownership.")
if sys.argv[1] == "create":
    try:
        os.mkdir(sys.argv[2], 0o700, dir_fd=home)
    except FileExistsError:
        pass
workspace = os.open(sys.argv[2], flags, dir_fd=home)
if os.fstat(workspace).st_uid != uid:
    raise SystemExit("Unexpected workspace ownership.")
PY
}

print_host_key() { ssh-keygen -y -f "$hostkey" | awk '{print $1, $2}'; }

wait_for_access() {

	local start=$SECONDS receipt=/run/agentswsl-mask-ready
	[[ -f $scanner && ! -L $scanner && $(stat -c %u "$scanner") == 0 &&
	   $((8#$(stat -c %a "$scanner") & 0022)) == 0 ]] || fail 'Untrusted protected-file verifier.'

	while (( SECONDS - start < 14400 )); do
		if systemctl is-failed --quiet agentswsl-hide.service; then fail 'The protected-file check failed.'; fi

		if [[ ! -e $state/mount-transaction && ! -L $state/mount-transaction && -s $receipt &&
			  ! -L $receipt && -f $receipt && $(stat -c %u "$receipt") == 0 &&
			  $((8#$(stat -c %a "$receipt") & 0022)) == 0 ]] && "$scanner" --check-ready; then
			return
		fi
		sleep 1
	done
	fail 'Protected-file verification did not complete within four hours.'
}

case ${1:-} in
install)
	[[ $# == 3 || $# == 4 ]] || fail 'Expected an owner ID, Ed25519 key and launcher.'
	select_client "${4-antigravity}"
	check_owner "$2"
	[[ $3 =~ ^AAAAC3NzaC1lZDI1NTE5AAAAI[A-Za-z0-9+/]{43}$ ]] || fail 'Invalid Ed25519 public key.'

	if [[ ! -e $identity ]]; then mkdir -m 0700 -- "$identity" || [[ -d $identity ]]; fi
	check_directory "$identity"
	exec 9>"$identity/install.lock"
	flock -x 9
	stage=$(mktemp -d "$identity/install.XXXXXXXX")
	trap 'rm -rf -- "$stage"' EXIT
	printf 'ssh-ed25519 %s\n' "$3" > "$stage/authorized_keys"
	ssh-keygen -l -f "$stage/authorized_keys" >/dev/null || fail 'Malformed Ed25519 key.'
	library=$stage

	if [[ -x /usr/sbin/sshd ]]; then
		server=/usr/sbin/sshd
	elif [[ -x $identity/sshd && -f $identity/libwrap.so.0 ]]; then
		server=$identity/sshd
		library=$identity
	else
		download_server "$stage"
		server=$stage/sshd
	fi
	prepare_privsep
	prepare_runtime
	check_agent_workspace create

	if [[ ! -e $hostkey ]]; then
		ssh-keygen -q -t ed25519 -N '' -C agentswsl-native -f "$stage/host-key"
		mv -T -- "$stage/host-key" "$hostkey"
	fi
	print_host_key > "$stage/host-key.pub"
	mv -T -- "$stage/host-key.pub" "$hostkey.pub"
	write_config "$stage/sshd_config"
	LD_LIBRARY_PATH="$library" "$server" -t -f "$stage/sshd_config"

	if [[ ! -e $public ]]; then mkdir -m 0755 -- "$public"; fi
	check_directory "$public"

	if [[ $server == "$stage/sshd" ]]; then
		mv -fT -- "$stage/libwrap.so.0" "$identity/libwrap.so.0"
		mv -fT -- "$stage/sshd" "$identity/sshd"
		server=$identity/sshd
	fi
	printf '%s\n' "$server" > "$stage/engine"
	printf '%s\n' "$2" > "$stage/owner"
	chmod 0644 "$stage/authorized_keys"
	# /etc and /var can be separate filesystems. Rename within /etc for atomic key replacement.
	auth_tmp=$(mktemp "$public/.authorized_keys.XXXXXXXX")
	trap 'rm -f -- "$auth_tmp"; rm -rf -- "$stage"' EXIT
	install -m 0644 "$stage/authorized_keys" "$auth_tmp"
	mv -fT -- "$auth_tmp" "$authorized"
	mv -fT -- "$stage/sshd_config" "$config"
	mv -fT -- "$stage/engine" "$identity/engine"
	mv -fT -- "$stage/owner" "$identity/owner"
	print_host_key
	;;
serve|host-key|client-key)
	[[ $EUID == 0 ]] || fail 'Expected a root-owned local transport invocation.'

	if [[ $1 == host-key ]]; then
		[[ $# == 1 ]] || fail 'Unexpected host-key arguments.'
	else
		[[ $# == 1 || $# == 2 ]] || fail 'Unexpected SSH transport arguments.'
		select_client "${2-antigravity}"
	fi
	check_directory "$state"
	check_directory "$identity"
	check_owner "$(cat "$identity/owner")"

	if [[ $1 == host-key ]]; then print_host_key; exit; fi
	check_directory "$public"
	[[ -f $authorized && ! -L $authorized && $(stat -c '%u:%a' "$authorized") == 0:644 ]] ||
		fail 'The launcher key is missing or unsafe.'

	if [[ $1 == client-key ]]; then cat "$authorized"; exit; fi
	prepare_runtime
	check_agent_workspace check
	server=$(cat "$identity/engine")

	case $server in
		/usr/sbin/sshd) unset LD_LIBRARY_PATH ;;
		"$identity/sshd") export LD_LIBRARY_PATH="$identity" ;;
		*) fail 'Unknown SSH engine.' ;;
	esac
	wait_for_access
	exec "$server" -i -e -f "$config"
	;;
*) fail 'Unknown action.' ;;
esac
