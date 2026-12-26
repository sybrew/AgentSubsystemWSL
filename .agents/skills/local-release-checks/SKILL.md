---
name: local-release-checks
description: >-
  Run AgentSubSystem's Windows release checks on the local machine, without
  pushing a tag or using GitHub Actions. Use when a release job fails, when
  changing the installer, launcher, or release tests, or before asking for a
  commit or tag.
license: MIT
---

# Local release checks

The goal is not to make the test work per se (that would be chasing a faux goal), but to make the program resilient and stable (the tests are helpers in that).

Run these on the source tree before asking for a commit, tag, or another GitHub run. Do not push, delete tags, or open Actions to discover a result.

## Windows job

Use the background-only test selection by default. Before a local release check that needs desktop focus, ask the operator “May I take focus for the desktop tests?” Wait for explicit approval. Without it, run the background checks, list the desktop tests as pending and remind the operator to complete them before release. This applies to standalone UI fixtures too.

From the repository root. Use Windows PowerShell 5.1 for the PowerShell steps. `build/release.py` refuses an existing output directory, so each build needs a new folder.

```powershell
$env:GITHUB_EVENT_NAME = 'push'
$env:GITHUB_REF = 'refs/tags/v' + (Select-String -Path windows\Launcher.cs -Pattern 'AssemblyInformationalVersion\(\s*"([^"]+)"').Matches.Groups[1].Value
python -B build/draft.py --check-version
python -B tests/Test-Release.py
python -B tests/Test-ReleaseDraft.py
python -B tests/Test-ReleaseWorkflow.py
python -B build/release.py <tag> <new-directory-a>
python -B build/release.py <tag> <new-directory-b>
```

`--check-version` only reads the launcher version. It does not contact GitHub. Do not run `build/draft.py` without `--check-version` unless the person asked to publish a draft.

Expand `<new-directory-a>\*-portable.zip`. In Windows PowerShell, run `tests\AgentsWSL.ReleaseMsi.Tests.ps1 -Lifecycle` with both MSIs, the setup EXE, the expanded payload, and the version. The arguments are in [docs/Verification.md](../../../docs/Verification.md). Then copy `tests` into that payload and run its `tests\AgentsWSL.Tests.ps1`. That is the packaged offline driver.

The driver reports pending desktop suites by default. After approval, pass `-IncludeDesktop` to run the full set. Use `-ListOnly` to preview either selection without opening any windows. The hosted release job already includes the desktop suites.

## Runner temporary folder

The hosted job's temporary folder is a directory junction. A normal local temp folder hides path differences that the runner exposes. Before trusting a Windows pass, run the Python suites with `TEMP` and `TMP` set to a junction that points at a real folder:

```powershell
cmd /c mklink /J <junction> <real-folder>
$env:TEMP = '<junction>'
$env:TMP = '<junction>'
```

Remove the junction with `cmd /c rmdir <junction>` when finished. Do not delete the real folder through the junction by mistake.

## What a local pass does not prove

A non-administrator session does not exercise the hosted runner. The `windows-2025` image sets `ConsentPromptBehaviorAdmin` to 0. The job is an administrator in an interactive session and has no second, ordinary user token. Opening the installed app from that process would keep administrator rights, so the installer returns Windows error 5 and the install still succeeds.

Say when the local account is not an administrator. Do not start a consent prompt unless the person at the machine asked for an elevated run. Do not describe the non-administrator result as coverage of that job.

Linux guest checks in the release workflow need Ubuntu. Run them only when a Linux shell is available. A Windows pass does not cover them.

## A failing check

Read the failure as a statement about the program. Change the program when it does something it should not do, or fails to do something it should. Change a test when the test demands behavior the program should not have. Leave the hosted condition named in the result. A green run that skipped the condition is not evidence the condition is handled.
