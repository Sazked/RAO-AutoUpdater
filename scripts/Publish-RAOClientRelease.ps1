[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string]$ArchivePath,

    [Parameter(Mandatory)]
    [ValidatePattern('^[0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z.-]+)?$')]
    [string]$Version,

    [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9._-]*\.exe$')]
    [string]$Executable = 'rao-client.exe',

    [string]$Repository = 'Sazked/RAO-AutoUpdater',

    # Solo para volver atras a proposito: publica un cliente sin Easy Anti-Cheat.
    [switch]$SinProteccion,

    [switch]$Publish
)

$ErrorActionPreference = 'Stop'

# Canal PvP: nunca publicar aca versiones ni archivos de la linea RPG
# (Sazked/RAO-AutoUpdater-RPG). Un cliente o launcher RPG en este canal le
# llegaria a todos los jugadores PvP.
if ($Repository -ne 'Sazked/RAO-AutoUpdater') {
    throw "Este script publica solo en Sazked/RAO-AutoUpdater (PvP), no en '$Repository'."
}
if ($Version -match 'rpg' -or (Split-Path -Leaf $ArchivePath) -match 'rpg') {
    throw "'$Version' / '$ArchivePath' es de la linea RPG: se publica con los scripts de Sazked/RAO-AutoUpdater-RPG."
}


function Require-Command([string]$Name) {
    if (-not (Get-Command $Name -ErrorAction SilentlyContinue)) {
        throw "Required command '$Name' was not found."
    }
}

$repositoryRoot = Split-Path -Parent $PSScriptRoot
$archive = Get-Item -LiteralPath $ArchivePath
if ($archive.Extension -ne '.zip') {
    throw 'ArchivePath must point to a .zip file.'
}

Add-Type -AssemblyName System.IO.Compression.FileSystem
$zip = [System.IO.Compression.ZipFile]::OpenRead($archive.FullName)
try {
    $entry = $zip.Entries | Where-Object { $_.FullName -eq $Executable } | Select-Object -First 1
    if ($null -eq $entry) {
        throw "The ZIP must contain '$Executable' at its root."
    }

    # Las mismas piezas que el launcher exige para abrir el juego protegido.
    if (-not $SinProteccion) {
        $required = @(
            'start_protected_game.exe',
            'EasyAntiCheat/EasyAntiCheat_EOS_Setup.exe',
            'EasyAntiCheat/Settings.json',
            'EasyAntiCheat/Certificates/base.bin',
            'EasyAntiCheat/Certificates/base.cer',
            'eos/bin/windows/EOSSDK-Win64-Shipping.dll',
            'eos/bin/windows/libeosg.windows.template_release.x86_64.dll',
            'xaudio2_9redist.dll'
        )
        $missing = @($required | Where-Object {
            $name = $_
            -not ($zip.Entries | Where-Object { $_.FullName -eq $name -and $_.Length -gt 0 })
        })
        if ($missing.Count -gt 0) {
            throw "El zip no tiene la proteccion de Easy Anti-Cheat. Falta: $($missing -join ', '). No se publico nada. Para volver atras a proposito, usa -SinProteccion."
        }
    }
}
finally {
    $zip.Dispose()
}

$tag = "v$Version"
$assetName = $archive.Name
$sha256 = (Get-FileHash -Algorithm SHA256 -LiteralPath $archive.FullName).Hash.ToLowerInvariant()
$downloadUrl = "https://github.com/$Repository/releases/download/$tag/$assetName"
$manifest = [ordered]@{
    version = $Version
    download_url = $downloadUrl
    sha256 = $sha256
    executable = $Executable
}
$manifestJson = $manifest | ConvertTo-Json

if (-not $Publish) {
    Write-Host 'Publication preview (no GitHub changes were made):'
    Write-Output $manifestJson
    Write-Host "Run again with -Publish to create release $tag and publish manifest.json."
    exit 0
}

Require-Command gh
Require-Command git

# gh y git escriben avisos y progreso en stderr. En Windows PowerShell 5.1,
# con 'Stop' eso corta el script aunque el comando haya salido bien; cada
# llamada nativa se valida abajo con $LASTEXITCODE.
$ErrorActionPreference = 'Continue'

Push-Location $repositoryRoot
try {
    $existingRelease = gh release view $tag --repo $Repository 2>$null
    if ($LASTEXITCODE -eq 0 -or $null -ne $existingRelease) {
        throw "Release $tag already exists. Refusing to overwrite it."
    }

    if ($PSCmdlet.ShouldProcess("GitHub release $tag", 'Create release and upload client archive')) {
        gh release create $tag $archive.FullName --repo $Repository --title "RAO Client $Version" --notes "Cliente Windows $Version para pruebas."
        if ($LASTEXITCODE -ne 0) {
            throw "GitHub release creation failed for $tag."
        }
    }

    $manifestPath = Join-Path $repositoryRoot 'manifest.json'
    if ($PSCmdlet.ShouldProcess($manifestPath, 'Write update manifest')) {
        [System.IO.File]::WriteAllText($manifestPath, "$manifestJson`n", [System.Text.UTF8Encoding]::new($false))
        git add -- manifest.json
        git commit -m "release: publicar cliente $Version" -m "Se publicó el manifiesto de actualización del cliente $Version."
        if ($LASTEXITCODE -ne 0) {
            throw 'Could not commit manifest.json.'
        }
        git push origin main
        if ($LASTEXITCODE -ne 0) {
            throw 'Could not push manifest.json to main.'
        }
    }
}
finally {
    Pop-Location
}

Write-Host "Published $Version. Manifest: https://raw.githubusercontent.com/$Repository/main/manifest.json"
