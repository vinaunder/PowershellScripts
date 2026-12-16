<#
.SYNOPSIS
    Importa pacotes npm para um feed do Azure DevOps Artifacts.
    Para cada pacote verifica se name@version ja existe no feed; se nao existir, faz npm publish.

.MODOS
    1) -Folder       : publica todos os .tgz de uma pasta (use -Recurse para subpastas)
    2) -PackageLock  : le um package-lock.json (v1, v2 ou v3), baixa cada pacote com npm pack
                       a partir do registry de origem e publica no feed
    3) -TgzPath      : publica um ou mais .tgz informados diretamente

.EXEMPLOS
    $feed = "https://pkgs.dev.azure.com/MinhaOrg/MeuProjeto/_packaging/MeuFeed/npm/registry/"

    .\Import-NpmToAzureFeed.ps1 -Registry $feed -Folder C:\libs -Recurse
    .\Import-NpmToAzureFeed.ps1 -Registry $feed -PackageLock .\package-lock.json
    .\Import-NpmToAzureFeed.ps1 -Registry $feed -TgzPath C:\libs\minha-lib-1.2.3.tgz

    # Com PAT (escopo Packaging: Read & write), sem precisar de .npmrc configurado:
    .\Import-NpmToAzureFeed.ps1 -Registry $feed -Folder C:\libs -Pat $env:AZDO_PAT

    # Simulacao (nao publica nada):
    .\Import-NpmToAzureFeed.ps1 -Registry $feed -PackageLock .\package-lock.json -WhatIf
#>
[CmdletBinding(SupportsShouldProcess, DefaultParameterSetName = 'Tgz')]
param(
    [Parameter(Mandatory)]
    [string]$Registry,

    [Parameter(Mandatory, ParameterSetName = 'Folder')]
    [string]$Folder,

    [Parameter(ParameterSetName = 'Folder')]
    [switch]$Recurse,

    [Parameter(Mandatory, ParameterSetName = 'Lock')]
    [string]$PackageLock,

    # Registry de onde os pacotes do package-lock serao baixados
    [Parameter(ParameterSetName = 'Lock')]
    [string]$SourceRegistry = 'https://registry.npmjs.org/',

    # Incluir dependencias "dev": true do package-lock (padrao: sim)
    [Parameter(ParameterSetName = 'Lock')]
    [switch]$ExcludeDev,

    [Parameter(Mandatory, ParameterSetName = 'Tgz')]
    [string[]]$TgzPath,

    # PAT do Azure DevOps. Se omitido, usa a autenticacao do seu .npmrc atual.
    [string]$Pat,

    # Tag usada em versoes prerelease (ex: 1.0.0-beta.1); o npm exige --tag nesses casos
    [string]$PrereleaseTag = 'prerelease'
)

$ErrorActionPreference = 'Stop'
if (-not $Registry.EndsWith('/')) { $Registry += '/' }

$workDir = Join-Path ([IO.Path]::GetTempPath()) ("npm-import-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $workDir | Out-Null

$stats = [ordered]@{ Publicados = 0; JaExistiam = 0; Falhas = 0 }
$failures = New-Object System.Collections.Generic.List[string]

#region Helpers ---------------------------------------------------------------

function Invoke-Npm {
    param([string[]]$Arguments)
    $ErrorActionPreference = 'Continue'   # stderr do npm nao deve virar excecao
    $out = & npm @Arguments 2>&1 | ForEach-Object { "$_" }
    [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = ($out -join "`n") }
}

function Get-CommonArgs {
    $a = @('--registry', $Registry)
    if ($script:UserConfig) { $a += @('--userconfig', $script:UserConfig) }
    $a
}

function New-TempNpmrc {
    # Cria um .npmrc temporario com o PAT no formato exigido pelo Azure Artifacts
    $uri = [Uri]$Registry
    $path = $uri.AbsolutePath                         # /Org/Proj/_packaging/Feed/npm/registry/
    $base = $path -replace 'registry/$', ''           # /Org/Proj/_packaging/Feed/npm/
    $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($Pat))
    $lines = @("registry=$Registry", "always-auth=true")
    foreach ($p in @($path, $base)) {
        $prefix = "//$($uri.Host)$p"
        $lines += "${prefix}:username=azdo"
        $lines += "${prefix}:_password=$b64"
        $lines += "${prefix}:email=npm@azdo.local"
    }
    $file = Join-Path $workDir '.npmrc'
    Set-Content -Path $file -Value $lines -Encoding ascii
    $file
}

function Test-PackageExists {
    param([string]$Name, [string]$Version)
    $r = Invoke-Npm (@('view', "$Name@$Version", 'version', '--json') + (Get-CommonArgs))
    if ($r.ExitCode -eq 0 -and $r.Output.Trim()) { return $true }
    if ($r.Output -match 'E404|404 Not Found|is not in this registry|No match found') { return $false }
    if ($r.ExitCode -eq 0) { return $false }      # versao inexistente: saida vazia
    throw "Erro ao consultar $Name@$Version no feed:`n$($r.Output)"
}

function Get-TgzManifest {
    # Le name/version do package.json dentro do .tgz (pasta raiz nem sempre se chama "package")
    param([string]$Tgz)
    $list = & tar -tzf $Tgz 2>$null
    if ($LASTEXITCODE -ne 0) { throw "Nao foi possivel ler o arquivo $Tgz" }
    $entry = $list | Where-Object { $_ -match '^[^/]+/package\.json$' } | Select-Object -First 1
    if (-not $entry) { throw "package.json nao encontrado em $Tgz" }

    $dest = Join-Path $workDir ("x-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $dest | Out-Null
    & tar -xzf $Tgz -C $dest $entry 2>$null
    if ($LASTEXITCODE -ne 0) { throw "Falha ao extrair package.json de $Tgz" }
    $json = Get-Content (Join-Path $dest $entry) -Raw | ConvertFrom-Json
    Remove-Item $dest -Recurse -Force
    [pscustomobject]@{ Name = $json.name; Version = $json.version }
}

function Publish-Tgz {
    param([string]$Tgz, [string]$Name, [string]$Version)
    $npmArgs = @('publish', $Tgz) + (Get-CommonArgs)
    if ($Version -match '-') { $npmArgs += @('--tag', $PrereleaseTag) }

    if (-not $PSCmdlet.ShouldProcess("$Name@$Version", 'npm publish')) { return }
    $r = Invoke-Npm $npmArgs
    if ($r.ExitCode -eq 0) {
        Write-Host "  [PUBLICADO] $Name@$Version" -ForegroundColor Green
        $script:stats.Publicados++
    }
    elseif ($r.Output -match 'E409|409 Conflict|cannot publish over|previously published') {
        Write-Host "  [JA EXISTE] $Name@$Version (409)" -ForegroundColor DarkYellow
        $script:stats.JaExistiam++
    }
    else {
        Write-Host "  [FALHA]     $Name@$Version" -ForegroundColor Red
        Write-Host ($r.Output -split "`n" | Select-Object -Last 8 | Out-String) -ForegroundColor DarkRed
        $script:stats.Falhas++
        $script:failures.Add("$Name@$Version")
    }
}

function Import-Tgz {
    param([string]$Tgz)
    try {
        $m = Get-TgzManifest $Tgz
        Write-Host "-> $($m.Name)@$($m.Version)  ($([IO.Path]::GetFileName($Tgz)))"
        if (Test-PackageExists $m.Name $m.Version) {
            Write-Host "  [JA EXISTE] $($m.Name)@$($m.Version)" -ForegroundColor DarkYellow
            $script:stats.JaExistiam++
            return
        }
        Publish-Tgz -Tgz $Tgz -Name $m.Name -Version $m.Version
    }
    catch {
        Write-Host "  [FALHA] $Tgz : $($_.Exception.Message)" -ForegroundColor Red
        $script:stats.Falhas++
        $script:failures.Add($Tgz)
    }
}

function Get-LockPackages {
    # Retorna lista unica de name@version a partir do package-lock (v1, v2, v3)
    param([string]$Path)
    $lock = Get-Content $Path -Raw | ConvertFrom-Json
    $result = @{}

    if ($lock.packages) {
        # lockfileVersion 2 / 3
        foreach ($p in $lock.packages.PSObject.Properties) {
            $key = $p.Name; $v = $p.Value
            if ($key -eq '' -or $key -notmatch 'node_modules/') { continue }   # raiz / workspaces
            if ($v.link -or $v.inBundle -or -not $v.version) { continue }
            if ($ExcludeDev -and $v.dev) { continue }
            if ($v.resolved -and $v.resolved -notmatch '^https?://') { continue } # file:, git, etc.
            $name = if ($v.name) { $v.name } else { ($key -split 'node_modules/')[-1] }
            $result["$name@$($v.version)"] = [pscustomobject]@{ Name = $name; Version = $v.version }
        }
    }
    elseif ($lock.dependencies) {
        # lockfileVersion 1 (dependencias aninhadas)
        $stack = New-Object System.Collections.Stack
        $stack.Push($lock.dependencies)
        while ($stack.Count) {
            $deps = $stack.Pop()
            foreach ($d in $deps.PSObject.Properties) {
                $v = $d.Value
                if ($v.dependencies) { $stack.Push($v.dependencies) }
                if ($v.bundled -or -not $v.version) { continue }
                if ($ExcludeDev -and $v.dev) { continue }
                if ($v.version -notmatch '^\d') { continue }                    # file:, git, etc.
                $result["$($d.Name)@$($v.version)"] = [pscustomobject]@{ Name = $d.Name; Version = $v.version }
            }
        }
    }
    else { throw "Formato de package-lock nao reconhecido: $Path" }

    $result.Values | Sort-Object Name, Version
}

#endregion

#region Execucao --------------------------------------------------------------

try {
    if (-not (Get-Command npm -ErrorAction SilentlyContinue)) { throw 'npm nao encontrado no PATH.' }
    if (-not (Get-Command tar -ErrorAction SilentlyContinue)) { throw 'tar nao encontrado no PATH.' }
    if ($Pat) { $script:UserConfig = New-TempNpmrc }

    Write-Host "Feed destino: $Registry`n" -ForegroundColor Cyan

    switch ($PSCmdlet.ParameterSetName) {

        'Folder' {
            if (-not (Test-Path $Folder -PathType Container)) { throw "Pasta nao encontrada: $Folder" }
            $files = Get-ChildItem -Path $Folder -Filter *.tgz -File -Recurse:$Recurse
            Write-Host "$($files.Count) arquivo(s) .tgz encontrados em $Folder`n"
            foreach ($f in $files) { Import-Tgz $f.FullName }
        }

        'Tgz' {
            foreach ($t in $TgzPath) {
                if (-not (Test-Path $t -PathType Leaf)) {
                    Write-Host "[FALHA] Arquivo nao encontrado: $t" -ForegroundColor Red
                    $stats.Falhas++; $failures.Add($t); continue
                }
                Import-Tgz (Resolve-Path $t).Path
            }
        }

        'Lock' {
            if (-not (Test-Path $PackageLock -PathType Leaf)) { throw "Arquivo nao encontrado: $PackageLock" }
            $pkgs = @(Get-LockPackages $PackageLock)
            Write-Host "$($pkgs.Count) pacote(s) unicos no package-lock`n"
            $packDir = Join-Path $workDir 'pack'
            New-Item -ItemType Directory -Path $packDir | Out-Null

            $i = 0
            foreach ($p in $pkgs) {
                $i++
                Write-Host "-> [$i/$($pkgs.Count)] $($p.Name)@$($p.Version)"
                try {
                    if (Test-PackageExists $p.Name $p.Version) {
                        Write-Host "  [JA EXISTE] $($p.Name)@$($p.Version)" -ForegroundColor DarkYellow
                        $stats.JaExistiam++
                        continue
                    }
                    # Baixa o .tgz do registry de origem (sem o userconfig do feed)
                    $r = Invoke-Npm @('pack', "$($p.Name)@$($p.Version)", '--json',
                                      '--pack-destination', $packDir, '--registry', $SourceRegistry)
                    if ($r.ExitCode -ne 0) { throw "npm pack falhou:`n$($r.Output)" }
                    $jsonStart = $r.Output.IndexOf('[')
                    $fileName = ($r.Output.Substring($jsonStart) | ConvertFrom-Json)[0].filename
                    $tgz = Join-Path $packDir $fileName

                    Publish-Tgz -Tgz $tgz -Name $p.Name -Version $p.Version
                    Remove-Item $tgz -Force -ErrorAction SilentlyContinue
                }
                catch {
                    Write-Host "  [FALHA] $($p.Name)@$($p.Version): $($_.Exception.Message)" -ForegroundColor Red
                    $stats.Falhas++
                    $failures.Add("$($p.Name)@$($p.Version)")
                }
            }
        }
    }
}
finally {
    Remove-Item $workDir -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host "`n===== Resumo =====" -ForegroundColor Cyan
$stats.GetEnumerator() | ForEach-Object { Write-Host ("{0,-12}: {1}" -f $_.Key, $_.Value) }
if ($failures.Count) {
    Write-Host "`nFalhas:" -ForegroundColor Red
    $failures | ForEach-Object { Write-Host "  - $_" -ForegroundColor Red }
    exit 1
}

#endregion
