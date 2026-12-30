# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

# Read only local, unredirected user files. Never send source files, parsing
# errors, account details or Windows paths to the guest or to diagnostics.
function Read-AgentsPermissionFile ( [string] $Directory, [string] $RelativePath ) {

	if ( $Directory -notmatch '\A[A-Za-z]:\\[^\\]' -or $Directory -match '\\\.|[. ](?:\\|\z)' ) { return }
	$path = [IO.Path]::Combine( $Directory, $RelativePath )
	$part = [IO.Path]::GetPathRoot( $path )

	foreach ( $component in $path.Substring( $part.Length ).Split( '\' ) ) {
		if ( $component -in '', '.', '..' -or $component -match '[:/]' ) { return }
		$part = [IO.Path]::Combine( $part, $component )

		if ( [IO.File]::GetAttributes( $part ) -band [IO.FileAttributes]::ReparsePoint ) { return }
	}

	$file = [IO.File]::OpenRead( $path )

	try {
		if ( $file.Length -gt 262144 ) { return }
		$bytes = [byte[]]::new( $file.Length )

		if ( $file.Read( $bytes, 0, $bytes.Length ) -ne $bytes.Length ) { return }
		return [Text.UTF8Encoding]::new( $false, $true ).GetString( $bytes ).TrimStart( [char]0xfeff )
	} finally {
		$file.Dispose()
	}
}

function ConvertFrom-AgentsPermissionToml ( [string] $Text ) {

	# Accept ordinary tables, dotted keys and single-line simple values only.
	# Reject the whole file for ambiguous syntax, including multiline strings.
	$string = '(?:"(?:[^"\\\x00-\x1f]|\\["\\])*"|''[^''\x00-\x1f]*'')'
	$key    = "(?:[A-Za-z0-9_-]+|$string)"
	$name   = "$key(?:[ \t]*\.[ \t]*$key)*"
	$array  = "\[[ \t]*(?:$string(?:[ \t]*,[ \t]*$string)*[ \t]*(?:,[ \t]*)?)?\]"
	$scalar = '(?:true|false|[+-]?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?)'
	$root   = [hashtable]::new( [StringComparer]::Ordinal )
	$tables = [Collections.Generic.HashSet[string]]::new( [StringComparer]::Ordinal )
	$dotted = [Collections.Generic.HashSet[string]]::new( [StringComparer]::Ordinal )
	$prefix = @()

	foreach ( $line in $Text -split "\r?\n" ) {
		if ( $line.Length -gt 16384 -or $line -match '[\x00-\x08\x0a-\x1f\x7f]' ) { return }

		if ( $line -cmatch '\A[ \t]*(?:#.*)?\z' ) { continue }
		$table = $line -cmatch "\A[ \t]*\[[ \t]*($name)[ \t]*\][ \t]*(?:#.*)?\z"

		if ( $table ) {
			$prefix = @()
		} elseif ( $line -cnotmatch "\A[ \t]*($name)[ \t]*=[ \t]*($string|$array|$scalar)[ \t]*(?:#.*)?\z" ) {
			return
		}

		$raw   = $Matches[2]
		$parts = $prefix + @(foreach ( $match in [regex]::Matches( $Matches[1], $key ) ) {
			ConvertFrom-AgentsPermissionString $match.Value
		})

		if ( $parts.Count -gt 16 ) { return }
		$node = $root

		for ( $i = 0; $i -lt $parts.Count - 1; $i++ ) {
			# Dotted keys can share a prefix, but cannot reopen a table
			# declared with a header. The reverse is invalid as well.
			if ( -not $table -and $i -ge $prefix.Length ) {
				$parent = $parts[0..$i] -join [char]31

				if ( $tables.Contains( $parent ) ) { return }
				[void] $dotted.Add( $parent )
			}
			$part = $parts[$i]

			if ( -not $node.ContainsKey( $part ) ) { $node[$part] = [hashtable]::new( [StringComparer]::Ordinal ) }
			$node = $node[$part]

			if ( $node -isnot [hashtable] ) { return }
		}
		$leaf = $parts[-1]

		if ( $table ) {
			$header = $parts -join [char]31

			if ( $dotted.Contains( $header ) -or -not $tables.Add( $header ) ) { return }

			if ( -not $node.ContainsKey( $leaf ) ) { $node[$leaf] = [hashtable]::new( [StringComparer]::Ordinal ) }

			if ( $node[$leaf] -isnot [hashtable] ) { return }
			$prefix = $parts
		} elseif ( $node.ContainsKey( $leaf ) ) {
			return
		} elseif ( $raw[0] -eq '[' ) {
			# Accept the array shape without retaining its contents.
			$node[$leaf] = @()
		} elseif ( $raw -cin 'true', 'false' ) {
			$node[$leaf] = $raw -ceq 'true'
		} elseif ( $raw -cmatch '\A[-+0-9]' ) {
			# Numbers in unrelated settings are valid but cannot name profiles.
			$node[$leaf] = $null
		} else {
			$node[$leaf] = ConvertFrom-AgentsPermissionString $raw
		}
	}

	return $root
}

function ConvertFrom-AgentsPermissionString ( [string] $Text ) {

	switch ( $Text[0] ) {
		'"' { return $Text.Substring( 1, $Text.Length - 2 ).Replace( '\"', '"' ).Replace( '\\', '\' ) }
		"'" { return $Text.Substring( 1, $Text.Length - 2 ) }
		default { return $Text }
	}
}

function ConvertFrom-AgentsPermissionJson ( [string] $Text ) {

	# The framework JSON reader preserves duplicate property names. Reject
	# duplicates and trailing commas instead of accepting ambiguous policies.
	if ( -not $Text -or $Text -match ',\s*[\]}]' ) { return }

	if ( -not ( 'System.Runtime.Serialization.Json.JsonReaderWriterFactory' -as [type] ) ) {
		Add-Type -AssemblyName System.Runtime.Serialization -ErrorAction Stop
	}
	$reader = [Runtime.Serialization.Json.JsonReaderWriterFactory]::CreateJsonReader(
		[Text.Encoding]::UTF8.GetBytes( $Text ), [Xml.XmlDictionaryReaderQuotas]::new()
	)
	try {
		$document = [Xml.XmlDocument]::new()
		$document.Load( $reader )
	} finally {
		$reader.Dispose()
	}

	return ConvertFrom-AgentsPermissionObject $document.DocumentElement
}

function ConvertFrom-AgentsPermissionObject ( [Xml.XmlElement] $Object ) {

	if ( $Object.GetAttribute( 'type' ) -cne 'object' ) { throw 'Expected a permission object.' }
	$data = [hashtable]::new( [StringComparer]::Ordinal )

	foreach ( $item in $Object.PSBase.ChildNodes ) {
		$field = $item.PSBase.LocalName

		if ( $item.PSBase.NamespaceURI ) { $field = $item.GetAttribute( 'item' ) }

		if ( $data.ContainsKey( $field ) ) { throw 'Duplicate setting.' }

		switch ( $item.GetAttribute( 'type' ) ) {
			'object' { $data[$field] = ConvertFrom-AgentsPermissionObject $item }
			'string' { $data[$field] = $item.PSBase.InnerText }
			'array' {
				foreach ( $part in $item.PSBase.ChildNodes ) {
					if ( $part.GetAttribute( 'type' ) -cne 'string' ) { throw 'Expected a list of strings.' }
				}
				$data[$field] = @()
			}
			default { $data[$field] = $null }
		}
	}

	return $data
}

function Test-AgentsPermissionFields ( $Data, [string[]] $Allowed ) {

	if ( $Data -isnot [hashtable] ) { return $false }

	foreach ( $field in $Data.PSBase.Keys ) {
		if ( $field -cnotin $Allowed ) { return $false }
	}

	return $true
}

function Get-AgentsAppPermissions ( [string] $Client, [string] $Directory ) {

	# Copy explicit network decisions and compatible review modes only.
	# Folder access comes from the current shares, never a Windows client.
	$preferences = @{}

	switch ( $Client ) {
		'codex' {
			$config = ConvertFrom-AgentsPermissionToml (Read-AgentsPermissionFile $Directory '.codex\config.toml')

			if ( -not $config -or $config.ContainsKey( 'profile' ) -or $config.ContainsKey( 'experimental_network' ) ) { return }
			$name = $config['default_permissions']

			if ( $name -is [string] -and (':workspace'.Equals( $name ) -or ':read-only'.Equals( $name )) ) {
				if ( $config.ContainsKey( 'sandbox_mode' ) -or $config.ContainsKey( 'sandbox_workspace_write' ) ) { return }
				if ( $config.ContainsKey( 'permissions' ) -and ($config['permissions'] -isnot [hashtable] -or
					$config['permissions'].ContainsKey( $name )) ) { return }
				$preferences.preset = $name
			} elseif ( $name -is [string] -and $name -cmatch '\A[A-Za-z0-9_-]+\z' -and $config['permissions'] -is [hashtable] ) {
				if ( $config.ContainsKey( 'sandbox_mode' ) -or $config.ContainsKey( 'sandbox_workspace_write' ) ) { return }
				$profile = $config['permissions'][$name]

				if ( -not (Test-AgentsPermissionFields $profile 'extends', 'description', 'network', 'workspace_roots') ) { return }

				if ( ':read-only'.Equals( $profile['extends'] ) ) {
					# Preserve the narrower file policy. Do not copy any
					# custom roots or expand its network permissions.
					$preferences.preset = ':read-only'
				} elseif ( -not ':workspace'.Equals( $profile['extends'] ) ) { return }

				if ( $profile.ContainsKey( 'description' ) -and $profile['description'] -isnot [string] ) { return }

				if ( $profile.ContainsKey( 'network' ) ) {
					$net = $profile['network']

					if ( -not (Test-AgentsPermissionFields $net 'enabled') -or $net['enabled'] -isnot [bool] ) { return }
					if ( -not $preferences.ContainsKey( 'preset' ) ) { $preferences.network = $net['enabled'] }
				}

				if ( $profile.ContainsKey( 'workspace_roots' ) ) {
					$roots = $profile['workspace_roots']

					if ( $roots -isnot [hashtable] ) { return }

					foreach ( $enabled in $roots.PSBase.Values ) {
						if ( $enabled -isnot [bool] -or -not $enabled ) { return }
					}
				}
			} elseif ( -not $config.ContainsKey( 'default_permissions' ) -and -not $config.ContainsKey( 'permissions' ) -and
				'read-only'.Equals( $config['sandbox_mode'] ) ) {
				$preferences.preset = ':read-only'
			} elseif ( -not $config.ContainsKey( 'default_permissions' ) -and -not $config.ContainsKey( 'permissions' ) -and
				'workspace-write'.Equals( $config['sandbox_mode'] ) ) {
				$policy = $config['sandbox_workspace_write']

				if ( -not (Test-AgentsPermissionFields $policy 'network_access', 'writable_roots') ) { return }

				if ( $policy.ContainsKey( 'writable_roots' ) -and $policy['writable_roots'] -isnot [array] ) { return }

				if ( $policy.ContainsKey( 'network_access' ) ) {
					if ( $policy['network_access'] -isnot [bool] ) { return }
					$preferences.network = $policy['network_access']
				}
			} else { return }

			# Only carry review preferences for the standard on-request policy.
			# Keep unattended modes, custom rules and managed requirements local.
			$reviewer = $config['approvals_reviewer']

			if ( 'on-request'.Equals( $config['approval_policy'] ) -and $reviewer -is [string] -and
				('user'.Equals( $reviewer ) -or 'auto_review'.Equals( $reviewer )) ) {
				$preferences.reviewer = $reviewer
			}
		}
		'grok' {
			$config = ConvertFrom-AgentsPermissionToml (Read-AgentsPermissionFile $Directory '.grok\config.toml')

			if ( -not (Test-AgentsPermissionFields $config['sandbox'] 'profile', 'auto_allow_bash') ) { return }
			$name = $config['sandbox']['profile']

			if ( $name -isnot [string] -or $name -in '', 'off', 'strict', 'workspace', 'read-only', 'devbox' ) { return }
			$policies = ConvertFrom-AgentsPermissionToml (Read-AgentsPermissionFile $Directory '.grok\sandbox.toml')

			if ( $policies['profiles'] -isnot [hashtable] ) { return }
			$policy   = $policies['profiles'][$name]

			if ( -not (Test-AgentsPermissionFields $policy 'extends', 'restrict_network', 'read_write') ) { return }

			if ( $policy.ContainsKey( 'extends' ) -and -not 'workspace'.Equals( $policy['extends'] ) ) { return }

			if ( $policy.ContainsKey( 'restrict_network' ) ) {
				if ( $policy['restrict_network'] -isnot [bool] ) { return }
				$preferences.network = -not $policy['restrict_network']
			}

			if ( $policy.ContainsKey( 'read_write' ) -and $policy['read_write'] -isnot [array] ) { return }
		}
		'grok-build' {
			$policy = ConvertFrom-AgentsPermissionJson (Read-AgentsPermissionFile $Directory '.cursor\sandbox.json')

			if ( -not (Test-AgentsPermissionFields $policy 'type', 'networkPolicy', 'additionalReadwritePaths', '$schema') ) { return }

			if ( $policy.ContainsKey( 'type' ) -and -not 'workspace_readwrite'.Equals( $policy['type'] ) ) { return }

			if ( $policy.ContainsKey( 'networkPolicy' ) ) {
				$net = $policy['networkPolicy']

				if ( -not (Test-AgentsPermissionFields $net 'default') ) { return }
				$preferences.network = 'allow'.Equals( $net['default'] )

				if ( -not $preferences.network -and -not 'deny'.Equals( $net['default'] ) ) { return }
			}

			if ( $policy.ContainsKey( 'additionalReadwritePaths' ) -and
				$policy['additionalReadwritePaths'] -isnot [array] ) { return }
		}
	}

	if ( $preferences.Count ) { return $preferences }
}

function Get-AgentsWindowsPermissions {
	param( [string] $UserDirectory = [Environment]::GetFolderPath( 'UserProfile' ), [string] $ForApp = 'sync' )

	$result = @{}

	foreach ( $client in 'codex', 'grok', 'grok-build' ) {
		if ( $ForApp -cne 'sync' -and $ForApp -cne $client ) { continue }

		try {
			$preferences = Get-AgentsAppPermissions $client $UserDirectory.TrimEnd( '\' )

			if ( $preferences ) { $result[$client] = $preferences }
		} catch {
			# Missing or unsupported settings leave this client in control.
			continue
		}
	}

	return $result
}
