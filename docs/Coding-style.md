# Code and interface conventions

The [Windows interface](#windows-interface) section covers new screens and changes to existing ones. The formatting rules adapt The SEO Framework's conventions to application code, build scripts and tests.

## Windows interface

Use **Home → Restrictions** as the reference for settings. Start with the [shared WinForms controls](../app/AgentsWSL.UiControls.ps1) and the [Restrictions dialog](../app/AgentsWSL.RestrictionsWindow.ps1). Match the behavior and spacing of related controls. Let the content determine the window size.

### Make each decision clear

- Group related settings under short, bold headings. State the scope once. Keep a setting's effect visible beside or below its label. Use tooltips for extra detail.
- Use a [switch](https://learn.microsoft.com/en-us/windows/apps/design/controls/toggles) for an immediate on/off change such as **Show missing apps**. Use checkboxes for a group of independent options. For two to five mutually exclusive choices, prefer a native radio group with a short explanation for each choice. Use a dropdown for longer lists.
- Save simple choices immediately. Give drafts a specific action such as **Save instructions**. On failure, restore the confirmed choice and preserve unsaved text, keyboard focus and scroll position.
- Prefer text labels for unfamiliar actions. Give icon buttons an accessible name, a tooltip and a keyboard path. Keep focus cues for keyboard users and ensure disabled captions remain readable in both themes. Respect Windows contrast colors.

### Space and size the layout

Use these starting values in logical pixels at 96 DPI. Keep related items closer together than separate groups.

| Relationship | Spacing |
| --- | --- |
| Control to its explanation | 2–4 px, aligned with the caption |
| Heading to its contents | 4–8 px |
| Adjacent action buttons | 8 px |
| Related choices | 12 px |
| Body to action row | 12–16 px |
| Between sections | 24 px |
| Dialog edges | 24 px horizontally, 20 px vertically |

- Build the complete dialog between `SuspendLayout()` and `ResumeLayout($true)`. Use `MonitorAwareForm` and `Initialize-UiHomeDialog`. On load and monitor changes, measure the current font, wrapped text, buttons and available working area. Avoid scaling an already scaled size.
- Use `SectionHeading` for headings that follow the parent font. In a table, set `AutoSize` on native dropdowns so the row follows the current font and border height. Let related panels stack when they no longer fit side by side.
- Use `New-UiHomeDialogLayout` for the body and `New-UiHomeDialogActions` with `Set-UiHomeDialogActionStyle` for the footer. Give extra space to the main editor or list. On short screens, scroll the body vertically and keep actions visible. Derive minimum width from the actions and padding.
- Keep actions, column dividers and inputs stationary during checks, loading, hover and errors. Reserve space for changing text at the current width. Use the status row for background work or show progress on the initiating button.
- Gray out unavailable actions, including their icons. During a launch, keep the progress indicator distinct, preserve keyboard focus and prevent repeat activation. Leave independent actions at full contrast.

These conventions apply [Microsoft’s Windows settings guidance](https://learn.microsoft.com/en-us/windows/apps/design/app-settings/guidelines-for-app-settings) and [Nielsen Norman Group’s guidance on grouping with whitespace](https://www.nngroup.com/articles/form-design-white-space/). Use the [interface checks](Verification.md#interface-checks) when reviewing changes.

## Spacing between statements

Leave one blank line between a finished statement and the next control structure at the same level. This includes `if`, `for`, `foreach`, `while`, `do`, `switch`, `try` and their language equivalents. Keep a comment explaining the next block directly above it, with the blank line before the comment. The first statement in a control body needs no leading blank line.

Keep related clauses together, including `else`, `catch`, `finally` and the trailing condition of a `do` loop. Keep short guards readable. In brace-delimited functions with several statements, leave a blank line after the opening brace and before a final return.

## PowerShell

Use tabs displayed at four columns. Put the opening brace of a function, branch or loop on the declaration or condition line. PowerShell requires braces even for a single-statement body. Keep `} elseif`, `} else`, `} catch`, `} finally` and `} while` or `} until` together. A short guard can stay on one line.

```powershell
if ( -not $items ) { return }

foreach ( $item in $items ) {
	Write-Output $item
}
```

Pad control conditions and .NET method arguments where the parser allows it. Keep casts, indexes, empty calls and command invocation syntax intact. Preserve PowerShell 5.1 continuation rules. A hashtable or script block passed as an argument belongs to its expression.

## C

Use tabs displayed at four columns. Put the opening brace on the header line. Use braces for a multiline condition, multiple statements, a paired branch and a `do … while` loop. Omit braces for a simple, unpaired control with one statement when doing so preserves its scope. Indent its body one level. A short `break;`, `continue;` or `return;` can share the header line. Put a return with a value on the next line. Keep braces when a declaration or nested branch needs its own scope.

```c
size_t count = 0;

for ( size_t i = 0; i < length; ++i )
	count += values[i];
```

## C#

Follow the C control-flow rules. Place namespace, type, method and property braces on the header line. Keep required blocks for declarations, exception handling and local lifetimes. Preserve which `if` owns an `else`. Consecutive `using` statements that manage one body can stay together. Collection initializers and expressions use their own C# syntax.

In C and C#, pad nonempty argument lists and control conditions. Wrap long calls at argument boundaries. Put Boolean operators at the start of continued conditions. Apply the C# rules to source compiled by PowerShell's `Add-Type` as well.

The native C++ Explorer extension follows the C brace and spacing rules. Keep Windows interface declarations and calling conventions intact. Use two spaces for its XML package manifest.

## Python

Use four spaces and the native colon-and-indentation syntax. Leave a blank line before a compound statement following a sibling statement, including `for`, `while`, `with`, `try` and `match`. Keep `elif`, `else`, `except` and `finally` attached to their statement. Comprehensions remain expressions. Keep ordinary Python call syntax and one space around assignment operators.

## Shell, batch and configuration

In Bash, use tabs for indentation, `if …; then … fi`, `case … esac` and `for/while/until …; do … done`. Keep the opening brace on the header line for a function. Place a blank line before a new standalone compound command following another command. Preserve pipelines, line continuations and here-document contents and terminators.

In Windows batch, use parentheses for grouped commands and keep `) else (` together. In YAML and JSON, use two-space indentation. Apply the relevant shell rules inside executable YAML steps. JSON objects, YAML mappings and PowerShell data files describe data and do not introduce control-flow scopes.

## Alignment and files

Align short groups of related assignments and table entries when that makes values easier to compare. Break a group if a long name would push its neighbors far to the right. Use LF and a final newline, with CRLF for Windows batch files. Preserve literal data, protocol records and fixtures byte for byte. Retain the UTF-8 BOM where Windows PowerShell 5.1 needs it for non-ASCII text.

Review broad style changes in three passes. Check indentation and line endings, then spacing and alignment, then grouping and wrapping. Parse or compile each affected language and run its behavioral tests.
