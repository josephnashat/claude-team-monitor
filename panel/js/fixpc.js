// Setup › Fix a PC: pick a problem, follow numbered steps. Each step is one command to paste into a
// normal PowerShell window on that PC, with what you should see. Static text only; DOM via h().
import { h } from './dom.js';

// Dark command box with a Copy button (falls back to selecting the text).
export function cmdBox(text, label = 'Command') {
  const code = h('code', { 'aria-label': label }, text);
  const status = h('small', { class: 'cmd-status', role: 'status' });
  const btn = h('button', { type: 'button', onclick: async () => {
    try {
      await navigator.clipboard.writeText(text);
      status.textContent = 'Copied. Paste it with a right-click in PowerShell.';
    } catch {
      const r = document.createRange();
      r.selectNodeContents(code);
      const sel = getSelection();
      sel.removeAllRanges();
      sel.addRange(r);
      status.textContent = 'Copy was refused. The text is selected, press Ctrl+C.';
    }
  } }, 'Copy');
  return h('div', null, h('div', { class: 'cmd' }, code, btn), status);
}

const PS = 'Normal PowerShell';
const LOG = '"$env:LOCALAPPDATA\\ClaudeMonitor\\reporter.log"';
export const REINSTALL_CMD = 'powershell -ExecutionPolicy Bypass -File install.ps1';

export const FIXES = [
  {
    id: 'stopped', title: 'Background check stopped', hint: 'No messages or updates arrive. "Stopped" badge on the PC.',
    safe: 'Safe: step 1 changes nothing',
    why: 'The once-a-minute check delivers messages and updates. Look at it first, then restart it.',
    steps: [
      { title: 'See if the check exists and when it last ran', where: PS,
        cmd: "Get-ScheduledTask 'ClaudeMonitor switch' | Select-Object State; Get-ScheduledTaskInfo 'ClaudeMonitor switch' | Select-Object LastRunTime, LastTaskResult",
        see: 'State Ready (or Running), a LastRunTime from the last minute, and LastTaskResult 0.' },
      { title: 'Restart it', where: PS, cmd: "Start-ScheduledTask 'ClaudeMonitor switch'",
        see: 'Nothing is printed. The "Stopped" badge here clears within a minute.' },
    ],
    tip: 'Step 1 says it cannot find the task? An antivirus such as Avast may have removed it. Allow the ClaudeMonitor folder in the antivirus, then use "Reinstall the reporter".',
  },
  {
    id: 'updating', title: 'Not updating', hint: 'The PC stays on an old reporter version.', safe: 'Safe: changes nothing',
    why: 'See which version is installed, then what the last update attempts said.',
    steps: [
      { title: 'Show the installed version', where: PS,
        cmd: 'Select-String -Path "$env:LOCALAPPDATA\\ClaudeMonitor\\ClaudeMonitor.psm1" -Pattern "ReporterVersion = " | Select-Object -First 1 -ExpandProperty Line',
        see: "A line like $script:ReporterVersion = '1.3.3'." },
      { title: 'Show the update lines in the log', where: PS,
        cmd: `Select-String ${LOG} -Pattern 'update' | Select-Object -Last 5 | ForEach-Object Line`,
        see: 'Lines like "update 1.3.3: ok". A failed line names the reason.' },
    ],
    tip: 'No update lines at all? The background check is probably stopped: use "Background check stopped" first.',
  },
  {
    id: 'reports', title: 'No reports arriving', hint: '"Last seen" is old, but the PC is on.', safe: 'Safe: changes nothing',
    why: 'The log shows every report the PC tried to send and what the server answered.',
    steps: [
      { title: 'Show the latest log lines', where: PS, cmd: `Get-Content ${LOG} -Tail 20`,
        see: 'Recent "send report" lines. "bad_token" means this PC was deleted here: add it again with a new install command.' },
    ],
    tip: 'Message text is never written to the log, so the output is safe to share with Joe or Claude.',
  },
  {
    id: 'reinstall', title: 'Reinstall the reporter', hint: 'Files are missing, or nothing else worked.', safe: 'Keeps the saved settings',
    why: 'Installs the reporter again with the settings already saved on the PC, and recreates the background check.',
    steps: [
      { title: 'Download and unzip the reporter', where: 'Browser',
        cmd: 'https://github.com/josephnashat/claude-team-monitor/archive/refs/heads/main.zip',
        see: 'A folder claude-team-monitor-main. Open it, then its reporter folder.' },
      { title: 'Open PowerShell in that folder and run', where: PS, cmd: REINSTALL_CMD,
        see: '"Registered and started the scheduled task" and "Test call result: ok".' },
    ],
    tip: 'Never use "Run as administrator". The install refuses and changes nothing.',
  },
  {
    id: 'remove', title: 'Remove the reporter', hint: 'The PC leaves the team.', safe: 'Removes the reporter from the PC',
    why: 'Removes the reporter and its hooks and restores the previous status line.',
    steps: [
      { title: 'Uninstall', where: PS, cmd: 'powershell -ExecutionPolicy Bypass -File "$env:LOCALAPPDATA\\ClaudeMonitor\\uninstall.ps1"',
        see: '"Removed the scheduled task" and "Uninstalled".' },
    ],
    tip: 'Afterwards revoke the PC in Setup › PCs so its token stops working.',
  },
];

let current = 'stopped';

export function fixPcArea() {
  const body = h('section', { class: 'card fix-body', 'aria-live': 'polite' });
  const buttons = FIXES.map((f) => h('button', { type: 'button', 'aria-pressed': String(f.id === current), onclick: () => {
    current = f.id;
    for (const [i, b] of buttons.entries()) b.setAttribute('aria-pressed', String(FIXES[i].id === current));
    draw();
  } }, h('strong', null, f.title), h('small', null, f.hint)));
  function draw() {
    const f = FIXES.find((x) => x.id === current);
    body.replaceChildren(
      h('div', { class: 'page-head', style: 'margin:0' }, h('h2', null, f.title), h('span', { class: 'badge ok' }, f.safe)),
      h('p', { class: 'muted', style: 'margin:0' }, f.why),
      h('ol', { class: 'steps' }, f.steps.map((s, i) => h('li', { class: 'step', style: 'padding:0' },
        h('span', { class: 'step-n', style: 'background:var(--accent);border-color:var(--accent);color:var(--accent-ink)' }, String(i + 1)),
        h('div', { class: 'step-body' },
          h('div', { class: 'acc-name' }, h('h3', { style: 'margin:0' }, s.title), h('span', { class: 'badge where' }, s.where)),
          cmdBox(s.cmd, s.title),
          h('p', null, h('strong', null, 'You should see: '), s.see))))),
      h('p', { class: 'tip' }, f.tip));
  }
  draw();
  return h('div', { class: 'fix-layout' },
    h('div', { class: 'fix-list', role: 'group', 'aria-label': 'What is wrong' }, buttons), body);
}
