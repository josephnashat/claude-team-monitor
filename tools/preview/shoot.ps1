# Screenshots a dashboard page rendered with sample data (no sign-in, no network to Supabase).
# Usage: powershell -File tools\preview\shoot.ps1 -Page overview -Width 390 [-Height 2400] [-Dark] -Out out.png
# Needs a static server on the repo root: python -m http.server 8765 --bind 127.0.0.1
param(
  [string]$Page = 'overview',
  [int]$Width = 1440,
  [int]$Height = 2000,
  [switch]$Dark,
  [Parameter(Mandatory)][string]$Out
)
$ErrorActionPreference = 'Stop'
$root = Resolve-Path (Join-Path $PSScriptRoot '..\..')
# Build the preview page from the real index.html: same markup, fake db/auth through an import map.
$html = [IO.File]::ReadAllText((Join-Path $root 'panel\index.html'))
$map = @'
  <base href="/panel/">
  <script type="importmap">{"imports":{"/panel/js/db.js":"/tools/preview/fake-db.js","/panel/js/auth.js":"/tools/preview/fake-auth.js"}}</script>
'@
$html = $html -replace '<meta charset="utf-8">', ("<meta charset=`"utf-8`">`n" + $map)
$html = $html -replace '<script src="js/config.local.js"></script>', ''
[IO.File]::WriteAllText((Join-Path $PSScriptRoot 'index.html'), $html, (New-Object Text.UTF8Encoding $false))

$edge = 'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe'
$profile = Join-Path $env:TEMP ('cam-preview-' + [guid]::NewGuid().ToString('N'))
$args = @('--headless=new', '--disable-gpu', '--hide-scrollbars', '--disk-cache-size=1', "--user-data-dir=$profile",
  "--window-size=$Width,$Height", '--virtual-time-budget=4000', "--screenshot=$Out")
if ($Dark) { $args += '--force-dark-mode'; $args += '--blink-settings=preferredColorScheme=0' }
if ($Width -lt 600) {
  # Phone width: render inside a frame of that width; the window itself stays wider.
  $args = $args -replace '^--window-size=.*', "--window-size=600,$Height"
  $args += "http://127.0.0.1:8765/tools/preview/frame.html?w=$Width&h=$Height#$Page"
} else {
  $args += "http://127.0.0.1:8765/tools/preview/index.html#$Page"
}
$ErrorActionPreference = 'Continue'   # Edge writes harmless log lines to stderr
& $edge @args 2>&1 | Out-Null
$ErrorActionPreference = 'Stop'
Remove-Item -Recurse -Force $profile -ErrorAction SilentlyContinue
if (-not (Test-Path $Out)) { throw "No screenshot written for $Page" }
"saved $Out"
