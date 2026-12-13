---
description: Notify Joe (the monitor owner) on Telegram and the dashboard, now or when a condition becomes true
argument-hint: [when <condition>:] [<message>]
---

Send a notification to Joe, the owner of the Claude account monitor. The developer typed:

<notify-arguments>
$ARGUMENTS
</notify-arguments>

## 1. Split the arguments

- If the text above (trimmed) starts with `when ` (any letter case), the part after `when ` up to
  the `:` that ends the condition is the **condition** and everything after that `:` is the
  developer's **note** (trim the spaces around both). Usually this is the first `:`; if the
  condition itself contains a `:` (for example `when it is 17:30: time to go`), use judgement to
  pick the colon that really ends the condition. With no `:` at all, the whole text after `when `
  is the condition and there is no note.
- Otherwise the whole text is the **note** and there is no condition.
- With no condition, the note must not be empty: if it is, do not send anything and tell the
  developer how to use the command: `/notify-joe <message>` or `/notify-joe when <condition>: [<message>]`.
- The condition can be at most 200 characters and the note at most 400. If either is longer, do
  not send and do not shorten it yourself: tell the developer the limit.

## 2. Decide when to send

- **No condition:** send right away (step 3) with the note alone, then carry on with whatever you
  were doing.
- **With a condition:** do not send yet. Tell the developer in one line that you will notify Joe
  with the status when the condition is true, then keep working on the current task as usual.
  Check the condition whenever you naturally can (for example after running the tests or the
  build, or when the task is finished), with a real check such as running the command, never by
  assuming. Send exactly once, with a status line (below), as soon as one of these happens:
  - the condition is verifiably true;
  - it cannot be checked, turns out to be impossible, or becomes false for good (for example the
    build fails when the condition was "the build passes");
  - you are about to stop or hand back to the developer and it is still not true.

## 3. The status line (only when there is a condition)

Write one short status in plain English, at most 200 characters, that tells Joe the real outcome:
whether the condition was met, and the result in a few words. Examples:
`Status: done. Login page fixed; all 42 tests pass.`
`Status: not done. The build still fails with 3 errors in the payment module.`
`Status: stopped before it was true; waiting for the developer to answer a question.`
Say only what you verified. Never include code, file contents, command output, file paths,
prompts, credentials, tokens or other secrets.

The message to send is the developer's note exactly as written (never rephrase, translate or
summarize it), then a line break, then the status line. With no note, the message is the status
line alone.

## 4. Send

Run one of these commands (leave out `-Condition` when there is no condition). If both the Bash
tool and the PowerShell tool are available, use the Bash form:

- **Bash tool** (Git Bash):

  ```
  MSYS_NO_PATHCONV=1 powershell -NoProfile -ExecutionPolicy Bypass -File "{{REPORTER_HOME}}/notify.ps1" -Message '<message>' -Condition '<condition>'
  ```

  Wrap each value in single quotes and write every `'` inside a value as `'\''`. Nothing else
  needs escaping (`"`, `$`, backticks and `\` stay as they are inside single quotes).

- **PowerShell tool:**

  ```
  Set-ExecutionPolicy -Scope Process Bypass -Force; & "{{REPORTER_HOME}}/notify.ps1" -Message '<message>' -Condition '<condition>'
  ```

  Wrap each value in single quotes and double every single quote inside a value: `'` becomes
  `''`, and the typographic quotes `‘ ’ ‚ ‛` are doubled the same way. Nothing else needs
  escaping. Do not call `powershell -File` from the PowerShell tool: Windows PowerShell drops
  double quotes from the values.

Keep the developer's own line breaks inside the quotes as they are. The script waits for the
server and prints one line: `Notification sent.` or `Notification not sent: <reason>`. Show that
line to the developer.
If the reason is `rate_limited`, Joe has already received 20 notifications from this computer in
the last hour; do not retry. Do not retry other failures more than once.
