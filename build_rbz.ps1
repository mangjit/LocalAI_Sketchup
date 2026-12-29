# Build a clean, cross-platform SketchUp .rbz package from src/
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

$root = $PSScriptRoot
$src  = Join-Path $root 'src'
$dist = Join-Path $root 'dist'
New-Item -ItemType Directory -Path $dist -Force | Out-Null

$rbzPath = Join-Path $dist 'LocalAIStudio_v2.1.4.rbz'
if (Test-Path $rbzPath) { Remove-Item -LiteralPath $rbzPath -Force }

$files = @(
  @{ Src = (Join-Path $src  'local_ai_studio.rb');                 Entry = 'local_ai_studio.rb' },
  @{ Src = (Join-Path $src  'local_ai_studio\main.rb');            Entry = 'local_ai_studio/main.rb' },
  @{ Src = (Join-Path $src  'local_ai_studio\settings.rb');        Entry = 'local_ai_studio/settings.rb' },
  @{ Src = (Join-Path $src  'local_ai_studio\sketchup_tools.rb');  Entry = 'local_ai_studio/sketchup_tools.rb' },
  @{ Src = (Join-Path $src  'local_ai_studio\llm_client.rb');      Entry = 'local_ai_studio/llm_client.rb' },
  @{ Src = (Join-Path $src  'local_ai_studio\render_client.rb');   Entry = 'local_ai_studio/render_client.rb' },
  @{ Src = (Join-Path $src  'local_ai_studio\ui\index.html');      Entry = 'local_ai_studio/ui/index.html' },
  @{ Src = (Join-Path $src  'local_ai_studio\icons\local_ai.svg'); Entry = 'local_ai_studio/icons/local_ai.svg' },
  @{ Src = (Join-Path $root 'README.md');                          Entry = 'local_ai_studio/README.md' },
  @{ Src = (Join-Path $root 'LICENSE.txt');                        Entry = 'local_ai_studio/LICENSE.txt' }
)

$fs = [System.IO.File]::Open($rbzPath, [System.IO.FileMode]::Create)
try {
  $zip = New-Object System.IO.Compression.ZipArchive($fs, [System.IO.Compression.ZipArchiveMode]::Create, $false)
  try {
    foreach ($f in $files) {
      $entry = $zip.CreateEntry($f.Entry, [System.IO.Compression.CompressionLevel]::Optimal)
      $es = $entry.Open()
      try {
        $bytes = [System.IO.File]::ReadAllBytes($f.Src)
        $es.Write($bytes, 0, $bytes.Length)
      } finally { $es.Dispose() }
    }
  } finally { $zip.Dispose() }
} finally { $fs.Dispose() }

$hash = (Get-FileHash -LiteralPath $rbzPath -Algorithm SHA256).Hash.ToLower()
"$hash  LocalAIStudio_v2.1.4.rbz" | Set-Content -LiteralPath (Join-Path $dist 'SHA256SUMS.txt') -Encoding ASCII
Write-Output "Built $rbzPath ($((Get-Item $rbzPath).Length) bytes) SHA256=$hash"
