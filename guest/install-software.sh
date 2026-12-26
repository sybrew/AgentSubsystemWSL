#!/bin/bash
# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

# New-SoftwareBash appends the reviewed package/version arguments to this file.
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
umask 022

ubuntu_package_spec() {

	# Keep installed security updates within the pinned Ubuntu revision series.
	# APT needs the same exact version for the offline check and any repair.
	local spec=$1 name=${1%%=*} pin=${1#*=} status actual

	if [[ "$pin" =~ ubuntu[0-9.]*\.[0-9]+$ ]] &&
		status=$(dpkg-query -W -f='${Status} ${Version}' "$name" 2>/dev/null) &&
		[[ "$status" == 'install ok installed '* || "$status" == 'hold ok installed '* ]]; then
		actual=${status##* }

		if [[ "${actual%.*}" == "${pin%.*}" && "${actual##*.}" =~ ^[0-9]+$ ]] &&
			dpkg --compare-versions "$actual" gt "$pin"; then
			spec="$name=$actual"
		fi
	fi
	printf '%s\n' "$spec"
}

packages_installed() {

	local spec status audit
	audit=$(dpkg --audit) || return 1
	[ -z "$audit" ] || return 1

	for spec in "$@"; do
		status=$(dpkg-query -W -f='${Status} ${Version}' "${spec%%=*}" 2>/dev/null) || return 1

		case "$status" in
			"install ok installed "*|"hold ok installed "*) ;;
			*) return 1 ;;
		esac

		if [[ "$spec" == *=* && "${status##* }" != "${spec#*=}" ]]; then return 1; fi
	done
}

install_from_snapshot() {

	if [ "$snapshot_ready" = no ]; then
		"${apt[@]}" update --error-on=any
		snapshot_ready=yes
	fi
	"${apt[@]}" install -y --no-install-recommends --no-remove "$@"
}

resolves_locally() {

	# Ask the solver about transitive dependencies without changing package state.
	"${local_apt[@]}" --simulate install --no-install-recommends "$@" >/dev/null 2>&1
}

initialize_artifact_cache() {

	prefix=/opt/agentswsl-tools
	cache=/var/cache/agentswsl-artifacts
	install -d -m 755 "$prefix" "$cache"
	temp=$(mktemp -d "$prefix/.install.XXXXXXXX")
	trap 'rm -rf -- "$temp"' EXIT
}

install_ubuntu() {

	local snapshot=$1
	shift
	test "$(dpkg --print-architecture)" = amd64
	. /etc/os-release
	test "$ID" = ubuntu && test "$VERSION_ID" = 24.04 || { echo 'Ubuntu 24.04 required.' >&2; return 1; }
	initialize_artifact_cache
	cat > "$temp/ubuntu.sources" <<EOF
Types: deb
URIs: https://snapshot.ubuntu.com/ubuntu/$snapshot/
Suites: noble noble-updates noble-security
Components: main restricted universe multiverse
Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg
Check-Valid-Until: no
EOF
	# The timestamped archive is intentionally historical. Release signatures and
	# package hashes remain required. Do not mix in PPAs or vendor repositories.
	mkdir "$temp/empty"
	: > "$temp/empty.list"
	snapshot_ready=no
	local common=(apt-get -o "Dir::Etc::sourceparts=$temp/empty"
		-o APT::Get::List-Cleanup=false -o Acquire::AllowInsecureRepositories=false
		-o APT::Get::AllowUnauthenticated=false)
	apt=("${common[@]}" -o "Dir::Etc::sourcelist=$temp/ubuntu.sources")
	# APT needs its acquisition step even for a local .deb. --no-download
	# skips that step and can leave dpkg with a relative archive name.
	# Keep the solver offline by giving it no sources, lists or index caches.
	local_apt=("${common[@]}" -o "Dir::Etc::sourcelist=$temp/empty.list"
		-o "Dir::State::lists=$temp/empty" -o Dir::Cache::pkgcache= -o Dir::Cache::srcpkgcache= --no-remove)
	local spec packages=(gcc libc6-dev coreutils systemd util-linux xz-utils)

	for spec in "$@"; do
		packages+=("$(ubuntu_package_spec "$spec")")
	done

	if packages_installed "${packages[@]}" && resolves_locally "${packages[@]}"; then
		echo 'Ubuntu dependencies verified locally.'
		return 0
	fi
	install_from_snapshot "${packages[@]}"
	packages_installed "${packages[@]}" || { echo 'Ubuntu dependency verification failed.' >&2; return 1; }
}

verify_payload() {

	local payload=$1 digest=$2 checksum=sha256sum

	if [ "${#digest}" -eq 128 ]; then checksum=sha512sum; fi
	printf '%s  %s\n' "$digest" "$payload" | "$checksum" --check --status
}

install_artifact() {

	local id=$1 url=$2 hash=$3 pinned_version=${4:-} suffix=archive executable='' entry='' dest=''

	case "$id" in
		powershell|grok-build|chromium) suffix=deb ;;
		node|bun|lighthouse) test -n "$pinned_version" ;;
		codex-linux) entry=package.json ;;
		codex) entry=bin/codex.js; dest=codex ;;
		playwright-core|playwright) entry=package.json ;;
		playwright-mcp) entry=cli.js; dest=agentswsl-playwright-mcp ;;
		grok) entry=grok; dest=grok ;;
		agy) entry=antigravity; dest=agy ;;
		antigravity) entry=bin/antigravity-ide; dest=antigravity ;;
		*) echo "Unknown installer $id" >&2; return 1 ;;
	esac
	local active=''

	if [ -n "$pinned_version" ]; then
		# /usr/local/bin takes precedence over the baseline Grok Build deb's
		# /usr/bin entry. Preserve a newer working managed update on repair.
		active=$(readlink "/usr/local/bin/$id" || :)

		if [[ "$active" =~ ^/opt/agentswsl-tools/updates/$id-([0-9]+\.[0-9]+\.[0-9]+)-[a-f0-9]{64}/ ]]; then
			if [ -x "$active" ] && dpkg --compare-versions "${BASH_REMATCH[1]}" gt "$pinned_version"; then return 0; fi
		else
			active=''
		fi
	fi
	local payload="$cache/$hash.$suffix" dir="$prefix/$id-$hash"

	if ! { [ -f "$payload" ] && verify_payload "$payload" "$hash"; }; then
		curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' --retry 2 -o "$temp/download" "$url"
		verify_payload "$temp/download" "$hash" || { echo "Checksum mismatch for $id" >&2; return 1; }
		install -m 644 "$temp/download" "$payload"
	fi

	case "$id" in
		node|bun|lighthouse)
			# Setup and subsequent updates use the same release layout and checks.
			/usr/bin/python3 -IB "$temp/activate-agent-update.py" --bootstrap "$id" "$pinned_version" "$url" "$hash" "$payload"
			return ;;
	esac

	if [ "$suffix" = deb ]; then
		if resolves_locally "$payload"; then
			"${local_apt[@]}" install -y --no-install-recommends "$payload"
		else
			install_from_snapshot "$payload"
		fi

		case "$id" in
			powershell) executable=/usr/bin/pwsh; ln -sfnT "$executable" /usr/local/bin/powershell ;;
			grok-build)
				executable=/usr/bin/grok-build

				if [ -n "$active" ] && [ -x "$executable" ]; then ln -sfnT "$executable" /usr/local/bin/grok-build; fi ;;
			chromium) executable=/usr/bin/google-chrome ;;
		esac
		test -x "$executable"
		return
	fi

	if [ ! -f "$dir/$entry" ]; then
		local stage
		stage=$(mktemp -d "$temp/extract.XXXXXXXX")

		case "$id" in
			grok) gzip -dc "$payload" > "$stage/grok"; chmod 755 "$stage/grok" ;;
			agy) tar -xzf "$payload" -C "$stage" --no-same-owner antigravity ;;
			*) tar -xf "$payload" -C "$stage" --no-same-owner --strip-components=1 ;;
		esac
		test -f "$stage/$entry"
		chmod 755 "$stage"
		mv -T "$stage" "$dir"
	fi

	case "$id" in
		codex-linux) codex_platform="$dir" ;;
		playwright-core) playwright_core="$dir" ;;
		playwright|playwright-mcp)
			install -d -m 755 "$dir/node_modules"
			ln -sfnT "$playwright_core" "$dir/node_modules/playwright-core"

			if [ "$id" = playwright ]; then playwright_dir="$dir"
			else ln -sfnT "$playwright_dir" "$dir/node_modules/playwright"; fi ;;
		codex)
			test -f "$codex_platform/package.json"
			install -d -m 755 "$dir/node_modules/@openai"
			ln -sfnT "$codex_platform" "$dir/node_modules/@openai/codex-linux-x64" ;;
	esac

	if [ -n "$dest" ]; then
		test -x "$dir/$entry"
		ln -sfnT "$dir/$entry" "/usr/local/bin/$dest"
	fi
}
