---
description: Notify Joe (the monitor owner) on Telegram and the dashboard, now or when a condition becomes true
argument-hint: [when <condition>:] <message>
---

Send a notification to Joe, the owner of the Claude account monitor. The developer typed:

<notify-arguments>
$ARGUMENTS
</notify-arguments>

## 1. Split the arguments

- If the text above (trimmed) starts with `when ` (any letter case) and contains a `:`, the part
  between `when ` and the `:` that ends the condition is the **condition** and everything after
  that `:` is the **message** (trim the spaces around both). Usually this is the first `:`; if the
  condition itself contains a `:` (for example `when it is 17:30: time to go`), use judgement to
  pick the colon that really ends the condition.
- Otherwise the whole text is the **message** and there is no condition.
- If the message is empty, do not send anything: tell the developer how to use the command:
  `/notify-joe <message>` or `/notify-joe when <condition>: <message>`.
- The message can be at most 500 characters and the condition at most 200. If either is longer,
  do not send and do not shorten it yourself: tell the developer the limit.

## 2. Decide when to send

- **No condition:** send right away (step 3), then carry on with whatever you were doing.
- **With a condition:** do not send yet. Tell the developer in one line that you will notify Joe
  when the condition is true, then keep working on the current task as usual. Check the condition
  whenever you naturally can (for example after running the tests or the build, or when the task
  is finished), with a real check such as running the command, never by assuming. Send (step 3)
  only once the condition is verifiably true, and send only once.
  - If the condition cannot be checked, turns out to be impossible, or becomes false for good
    (for example the build fails when the condition was "the build passes"), do not send: tell
    the developer why.
  - If you are about to stop or hand back to the developer and the condition is still not true,
    do not send: tell the developer the notification was not sent and why.

## 3. Send

The message and the condition are sent **exactly as the developer wrote them**: never rephrase,
translate, summarize or add to them, and never add code, prompts, file contents, command output,
paths, credentials or other secrets. Run one of these commands (leave out `-Condition` when there
is no condition). If both the Bash tool and the PowerShell tool are available, use the Bash form:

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

Keep the developer's own line breaks inside the quotes as they are, and do not add any. The
script waits for the server and prints one line: `Notification sent.` or `Notification not sent: <reason>`. Show that line to the developer.
If the reason is `rate_limited`, Joe has already received 20 notifications from this computer in
the last hour; do not retry. Do not retry other failures more than once.
