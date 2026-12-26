# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

# Digests are SHA-256 unless an entry specifies a different algorithm.
@{
	Rootfs = @{
		Url    = 'https://cloud-images.ubuntu.com/wsl/releases/24.04/current/ubuntu-noble-wsl-amd64-wsl.rootfs.tar.gz'
		Sha256 = '8251e27ffff381a4af5f41dcb94d867de3e0d9774a9241908ab34555d99315ea'
	}
	Snapshot = '20261204T000000Z'
	Apt      = @{
		'git'             = '1:2.43.0-1ubuntu7.5'
		'curl'            = '8.5.0-2ubuntu10.16'
		'ca-certificates' = '20261130ubuntu0.24.04.1'
		'bubblewrap'      = '0.9.0-1ubuntu0.3'
		'php8.3-cli'      = '8.3.6-0ubuntu0.24.04.14'
		'composer'        = '2.7.1-2'
		'imagemagick'     = '8:6.9.12.98+dfsg1-5.2build2'
		'wl-clipboard'    = '2.2.1-1build1'
	}
	Artifacts = @(
		@{ Id = 'node'; Url = 'https://nodejs.org/dist/v22.24.0/node-v22.24.0-linux-x64.tar.xz'; Hash = 'd97f6cf3dcda8aac8401ffc168b0e6b6debb387a10816752e40e4bc88de33fa2' }
		@{ Id = 'bun'; Url = 'https://registry.npmjs.org/@oven/bun-linux-x64-baseline/-/bun-linux-x64-baseline-1.5.0.tgz'; Hash = '22a29a3bcb18c942c7267a9f902edf77c531b540fdd96d3c5236d05c39a875ef1bd6fbb728e2f414aa37362b428bbe0db9ad7e44448c741048c9cd5f3c04c2bc' }
		@{ Id = 'lighthouse'; Url = 'https://registry.npmjs.org/lighthouse/-/lighthouse-13.9.1.tgz'; Hash = '70418c16254541e8926aa4e0bedd73453caacd4f219dba3ab6cc41beb096f19c441e489e1fd12e12f5ab6e453f779d5a61824d723f127da23aeff706785d6cd0' }
		@{ Id = 'powershell'; Url = 'https://github.com/PowerShell/PowerShell/releases/download/v7.5.13/powershell_7.5.13-1.deb_amd64.deb'; Hash = '51c3172ee68251b8ef2a4ea1ce9ea2a2ada84c1010e2fdc49acf8257b964edfe' }
		@{ Id = 'codex-linux'; Url = 'https://registry.npmjs.org/@openai/codex/-/codex-0.173.0-linux-x64.tgz'; Hash = 'd625d999f5dda777d644801eaab13169756e6f0ebde52a494bf1c430cedd7f04d591475b18ad5f54b9102054faf073703805241d9a6f8c40daae0891ccd7c102' }
		@{ Id = 'codex'; Url = 'https://registry.npmjs.org/@openai/codex/-/codex-0.173.0.tgz'; Hash = '0e678b5eae6034492d2aa8b8937fd5a2507ca12e60dfa82d19b7793a8beec23ef0939a516ed45bf7428ebed533e3eda764f87618a0b46a9371915c98cff383d4' }
		@{ Id = 'chromium'; Url = 'https://dl.google.com/linux/chrome/deb/pool/main/g/google-chrome-stable/google-chrome-stable_158.0.8127.107-1_amd64.deb'; Hash = 'fad824640cf22c30d0107952e4fa725da307e249e3401ffce67106e9229d6c78' }
		@{ Id = 'grok'; Url = 'https://storage.googleapis.com/grok-build-public-artifacts/cli/grok-1.0.98-linux-x86_64.gz'; Hash = '769966e8394bd69cbb2c940c0ac83811838c6b9080480d86ad8aa5b045d84f30' }
		@{ Id = 'grok-build'; Url = 'https://downloads.cursor.com/aptrepo/pool/stable/c/cu/cursor_3.32.25_amd64.deb'; Hash = '17a136025eb9455475e2f45d7476d2494a20dc0988367fb4d731606bc2b4a150' }
		@{ Id = 'agy'; Url = 'https://storage.googleapis.com/antigravity-public/antigravity-cli/1.5.25-4542227695927296/linux-x64/cli_linux_x64.tar.gz'; Hash = 'b14aeb6be86ba4111ed327e18c6b7b624bb17d34dbf9d72b9e3abb77af7caf1108a45fe6f480764f1e95adeb684bc4112642bc0ce4d5a7637a6eef74edf85e0a' }
		@{ Id = 'antigravity'; Url = 'https://dl.google.com/release2/j0qc3/antigravity/stable/2.9.0-4671306730438656/linux-x64/Antigravity%20IDE.tar.gz'; Hash = 'f0193df2558e35ff98fafe829a5c318a1ae0957942343597eb9f97098e276b23' }
		@{ Id = 'playwright-core'; Url = 'https://registry.npmjs.org/playwright-core/-/playwright-core-1.66.0-alpha-2026-11-18.tgz'; Hash = '550eb4b4a3e3aa17ffded1c918ab90f109fa7b6f198a8ae1a668780c60594e1810a7981e65ec8a9aea09176a3f3b0401b392bb2cd921c4d6ce72506802272a3e' }
		@{ Id = 'playwright'; Url = 'https://registry.npmjs.org/playwright/-/playwright-1.66.0-alpha-2026-11-18.tgz'; Hash = 'a2d43e3c5ba3430512a5c2e3a19d73a1cc2910417fe5686c04a68eb99791849de27e3c91249b2429ea2c6b0e79598749cf09667ee80aece317fed7b2d44c6159' }
		@{ Id = 'playwright-mcp'; Url = 'https://registry.npmjs.org/@playwright/mcp/-/mcp-0.0.86.tgz'; Hash = 'e122fd39220d9a2937f8439b098248c47f0192172aa8653a08cf17220ced5b4d79881551f5647a434c45d7cd04af2fb1b84572c8ae6bea70b66ce837ce3802a0' }
	)
}
