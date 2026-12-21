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

    # rao-canal.exe del repo RAO-Launcher. Sin esto se compila de la copia
    # hermana RAO-Godot\RAO-Launcher (hace falta Go).
    [string]$RaoCanal,

    # Zip de la version anterior (opcional): solo para mostrar cuanto baja
    # quien la tiene instalada.
    [string]$Anterior,

    # Publica como antes: solo el zip entero, sin bloques. Es la vuelta atras
    # si la descarga por partes diera problemas.
    [switch]$SinBloques,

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

# Los controles del zip: se corren sobre el zip recibido y otra vez sobre el
# rearmado con bloques, que es el que se publica.
function Test-ClientZip([string]$Path) {
    $zip = [System.IO.Compression.ZipFile]::OpenRead($Path)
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
}

function Get-RaoCanal {
    if ($RaoCanal) {
        return (Get-Item -LiteralPath $RaoCanal).FullName
    }
    Require-Command go
    $launcher = Join-Path (Split-Path -Parent $repositoryRoot) 'RAO-Launcher'
    if (-not (Test-Path -LiteralPath (Join-Path $launcher 'cmd\rao-canal'))) {
        throw "No encontre $launcher\cmd\rao-canal. Pasa -RaoCanal <rao-canal.exe> o usa -SinBloques."
    }
    $exe = Join-Path ([System.IO.Path]::GetTempPath()) "rao-canal-$([guid]::NewGuid().ToString('N')).exe"
    Push-Location $launcher
    try {
        go build -o $exe ./cmd/rao-canal
        if ($LASTEXITCODE -ne 0) { throw 'No se pudo compilar rao-canal.' }
    }
    finally {
        Pop-Location
    }
    return $exe
}

Add-Type -AssemblyName System.IO.Compression.FileSystem
Test-ClientZip $archive.FullName

$tag = "v$Version"
$assetName = $archive.Name
$assets = @($archive.FullName)
$downloadUrl = "https://github.com/$Repository/releases/download/$tag/$assetName"
$manifest = [ordered]@{
    version = $Version
    download_url = $downloadUrl
    sha256 = $null
    executable = $Executable
}

# Salvo -SinBloques, el zip se rearma con rao-canal: los mismos archivos, cada
# bloque comprimido aparte, mas un indice (.blocks). Se suben los dos y el
# manifiesto suma blocks_url y blocks_sha256: el launcher nuevo baja solo lo
# que cambio; el viejo, el gate del cliente y el servidor los ignoran y siguen
# con download_url + sha256 del zip entero.
if ($SinBloques) {
    $manifest.sha256 = (Get-FileHash -Algorithm SHA256 -LiteralPath $archive.FullName).Hash.ToLowerInvariant()
}
else {
    $salida = Join-Path $archive.DirectoryName "bloques-$Version"
    if (Test-Path -LiteralPath $salida) {
        throw "Ya existe $salida. Borrala si queres armar los bloques de nuevo."
    }
    New-Item -ItemType Directory -Path $salida | Out-Null
    $canalExe = $null
    # Si algo falla, no queda nada armado a medias que trabe el reintento.
    try {
        $zipBloques = Join-Path $salida $assetName
        $indice = "$zipBloques.blocks"
        $argumentos = @('bloques', '-version', $Version, '-entrada', $archive.FullName, '-zip', $zipBloques, '-indice', $indice)
        if ($Anterior) {
            $argumentos += @('-anterior', (Get-Item -LiteralPath $Anterior).FullName)
        }
        $canalExe = Get-RaoCanal
        $json = & $canalExe @argumentos
        if ($LASTEXITCODE -ne 0) { throw 'rao-canal no pudo armar los bloques. No se publico nada.' }
        $resumen = ($json | Out-String) | ConvertFrom-Json
        # Los mismos frenos (Easy Anti-Cheat incluido) sobre el zip que se publica.
        Test-ClientZip $zipBloques
        $sha256 = (Get-FileHash -Algorithm SHA256 -LiteralPath $zipBloques).Hash.ToLowerInvariant()
        if ($sha256 -ne $resumen.zip_sha256) {
            throw 'El zip rearmado no coincide con lo que dice rao-canal.'
        }
    }
    catch {
        Remove-Item -LiteralPath $salida -Recurse -Force -ErrorAction SilentlyContinue
        throw
    }
    finally {
        # El rao-canal compilado al vuelo es temporal; el de -RaoCanal no se toca.
        if ($canalExe -and -not $RaoCanal) {
            Remove-Item -LiteralPath $canalExe -Force -ErrorAction SilentlyContinue
        }
    }
    $manifest.sha256 = $sha256
    $manifest.blocks_url = "https://github.com/$Repository/releases/download/$tag/$assetName.blocks"
    $manifest.blocks_sha256 = $resumen.indice_sha256
    $assets = @($zipBloques, $indice)
    Write-Host ("Zip rearmado: {0:N0} bytes (el recibido: {1:N0}). Indice: {2:N0} bytes." -f $resumen.zip_bytes, $archive.Length, $resumen.indice_bytes)
    if ($null -ne $resumen.baja_desde_anterior) {
        Write-Host ("Quien tiene la version anterior baja {0:N0} bytes." -f $resumen.baja_desde_anterior)
    }
}
$manifestJson = $manifest | ConvertTo-Json

if (-not $Publish) {
    Write-Host 'Publication preview (no GitHub changes were made):'
    Write-Output $manifestJson
    Write-Host "Assets: $($assets -join ', ')"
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
        gh release create $tag @assets --repo $Repository --title "RAO Client $Version" --notes "Cliente Windows $Version para pruebas."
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
