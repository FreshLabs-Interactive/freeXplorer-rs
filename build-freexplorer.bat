@echo off
rem ============================================================================
rem  freeXplorer-rs (experimental branch): install everything needed, then build.
rem
rem  Just double-click this file. Run it again any time to update and rebuild;
rem  whatever is already installed is skipped.
rem
rem  Everything below the PowerShell marker line is PowerShell. This top part
rem  only starts it, so no execution policy setting has to be changed.
rem ============================================================================
setlocal
title freeXplorer-rs build
set "FX_SELF=%~f0"
set "FX_PS=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
if exist "%SystemRoot%\Sysnative\WindowsPowerShell\v1.0\powershell.exe" set "FX_PS=%SystemRoot%\Sysnative\WindowsPowerShell\v1.0\powershell.exe"
"%FX_PS%" -NoProfile -ExecutionPolicy Bypass -Command "$t = [IO.File]::ReadAllText($env:FX_SELF); $m = '#==' + 'POWERSHELL==#'; & ([scriptblock]::Create($t.Substring($t.IndexOf($m))))"
set "FX_EXIT=%ERRORLEVEL%"
echo.
if not defined FX_NOPAUSE pause
exit /b %FX_EXIT%

#==POWERSHELL==#
# ---------------------------------------------------------------- settings ---
$RepoSlug    = 'PotatoMaster-007/freeXplorer-rs'
$Branch      = 'experimental'
$DefaultRepo = Join-Path $env:USERPROFILE 'freeXplorer-rs'   # not Desktop/Documents: OneDrive would sync the build
$MinRust     = [version]'1.95'
$NeedFreeGB  = 20

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

$WorkDir = Join-Path $env:LOCALAPPDATA 'freeXplorer-rs-build'
$LogFile = Join-Path $WorkDir 'build.log'
$Pf86    = ${env:ProgramFiles(x86)}

# ----------------------------------------------------------------- helpers ---
function Step($text) { Write-Host ''; Write-Host "==> $text" -ForegroundColor Cyan }
function Ok($text)   { Write-Host "    OK: $text" -ForegroundColor Green }
function Info($text) { Write-Host "    $text" }
function Warn($text) { Write-Host "    WARNING: $text" -ForegroundColor Yellow }

# Runs a console program, shows its output live, adds it to the log and returns its exit code.
# Windows PowerShell turns stderr lines into errors under 'Stop', and cargo reports on stderr.
function Invoke-Logged([string]$exe, [string[]]$arguments) {
    $old = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        & $exe @arguments 2>&1 | ForEach-Object {
            $line = "$_"
            Write-Host "    $line"
            Add-Content -LiteralPath $LogFile -Value $line -Encoding UTF8
        }
        return $LASTEXITCODE
    } finally { $ErrorActionPreference = $old }
}

# Same, but quiet: returns the output as text, or '' if the program fails.
function Get-Output([string]$exe, [string[]]$arguments) {
    $old = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = & $exe @arguments 2>$null
        if ($LASTEXITCODE -ne 0) { return '' }
        return ($out -join "`n").Trim()
    } catch { return '' } finally { $ErrorActionPreference = $old }
}

function Get-Download([string]$url, [string]$file) {
    for ($try = 1; $try -le 4; $try++) {
        try {
            Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue
            Invoke-WebRequest -Uri $url -OutFile $file -UseBasicParsing
            if ((Get-Item -LiteralPath $file).Length -gt 0) { return }
            throw 'the downloaded file is empty'
        } catch {
            if ($try -eq 4) { throw "Could not download $url`n    $($_.Exception.Message)`n    Check your internet connection, VPN or proxy and run this again." }
            Warn "download failed ($($_.Exception.Message)); trying again..."
            Start-Sleep -Seconds (3 * $try)
        }
    }
}

# ------------------------------------------------------- looking for tools ---
# Every Visual Studio / Build Tools install, optionally only those with a given component.
function Get-VsPath([string]$component) {
    $vswhere = Join-Path $Pf86 'Microsoft Visual Studio\Installer\vswhere.exe'
    if (-not (Test-Path -LiteralPath $vswhere)) { return @() }
    $query = @('-products', '*', '-property', 'installationPath', '-utf8')
    if ($component) { $query += @('-requires', $component) }
    return @((Get-Output $vswhere $query) -split "`r?`n" | Where-Object { $_ })
}

function Test-Msvc { return @(Get-VsPath $VcComponent).Count -gt 0 }

# The SDK has to have both the libraries (for the linker) and rc.exe (for the program's icon).
function Test-WindowsSdk {
    $root = Join-Path $Pf86 'Windows Kits\10'
    $lib  = @(Get-Item -Path (Join-Path $root "Lib\10.*\um\$SdkArch\kernel32.lib") -ErrorAction SilentlyContinue)
    $rc   = @(Get-Item -Path (Join-Path $root 'bin\10.*\x64\rc.exe') -ErrorAction SilentlyContinue)
    return ($lib.Count -gt 0 -and $rc.Count -gt 0)
}

# Folder holding libclang.dll for this machine. Visual Studio's copy comes first: its version is known to work.
function Find-LibClang {
    $places = @(Get-VsPath '' | ForEach-Object { Join-Path $_ "VC\Tools\Llvm\$ClangArch\bin" })
    if ($env:LIBCLANG_PATH) { $places += $env:LIBCLANG_PATH }
    $places += (Join-Path $env:ProgramFiles 'LLVM\bin')
    foreach ($p in $places) {
        if (Test-Path -LiteralPath (Join-Path $p 'libclang.dll')) { return $p }
    }
    return $null
}

# Always by full path: PowerShell doesn't notice a program that was installed after it started.
function Find-Rustup {
    $cargoHome = if ($env:CARGO_HOME) { $env:CARGO_HOME } else { Join-Path $env:USERPROFILE '.cargo' }
    $file = Join-Path $cargoHome 'bin\rustup.exe'
    if (Test-Path -LiteralPath $file) { return $file }
    $found = Get-Command rustup.exe -ErrorAction SilentlyContinue
    if ($found) { return $found.Source }
    return $null
}

function Get-RustVersion {
    $rustup = Find-Rustup
    if (-not $rustup) { return $null }
    $text = Get-Output $rustup @('run', $Toolchain, 'rustc', '--version')
    if ($text -match 'rustc (\d+\.\d+\.\d+)') { return [version]$Matches[1] }
    return $null
}

# -------------------------------------------------------------- the stages ---
function Install-CppTools {
    Step 'Step 1 of 4: C++ compiler, Windows SDK and Clang (Microsoft Build Tools)'
    $missing = @()
    if (-not (Test-Msvc))       { $missing += 'C++ compiler' }
    if (-not (Test-WindowsSdk)) { $missing += 'Windows SDK' }
    if (-not (Find-LibClang))   { $missing += 'Clang' }
    if ($missing.Count -eq 0) { Ok 'already installed'; return }

    Info "Missing: $($missing -join ', ')"
    $free = [math]::Floor((New-Object IO.DriveInfo $env:SystemDrive).AvailableFreeSpace / 1GB)
    if ($free -lt $NeedFreeGB) {
        throw "Drive $env:SystemDrive has $free GB free and this needs about $NeedFreeGB GB. Free some space and run this again."
    }

    Info 'Downloading the installer from Microsoft...'
    $setup = Join-Path $WorkDir 'vs_BuildTools.exe'
    Get-Download 'https://aka.ms/vs/17/release/vs_BuildTools.exe' $setup
    $sig = Get-AuthenticodeSignature -LiteralPath $setup
    if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch 'O=Microsoft Corporation') {
        throw 'The downloaded Build Tools installer is not correctly signed by Microsoft, so it was not run. Run this again.'
    }

    # An existing Build Tools 2022 gets the missing parts added; the full Visual Studio is never touched.
    $installerArgs = @()
    $vswhere = Join-Path $Pf86 'Microsoft Visual Studio\Installer\vswhere.exe'
    if (Test-Path -LiteralPath $vswhere) {
        $existing = Get-Output $vswhere @('-products', 'Microsoft.VisualStudio.Product.BuildTools', '-version', '[17.0,18.0)', '-latest', '-property', 'installationPath', '-utf8')
        if ($existing) { $installerArgs += @('modify', '--installPath', "`"$existing`"") }
    }
    foreach ($c in @($VcComponent, 'Microsoft.VisualStudio.Component.Windows11SDK.26100', 'Microsoft.VisualStudio.Component.VC.Llvm.Clang')) {
        $installerArgs += @('--add', $c)
    }
    $installerArgs += @('--passive', '--wait', '--norestart')

    Write-Host ''
    Write-Host '    Windows will now ask for permission: click YES.' -ForegroundColor Yellow
    Write-Host '    It downloads about 4 GB, so this can take a while. Leave the installer window open.' -ForegroundColor Yellow
    try {
        $p = Start-Process -FilePath $setup -ArgumentList $installerArgs -Verb RunAs -Wait -PassThru
    } catch {
        throw 'The Build Tools installer was not allowed to start. Run this again and click YES when Windows asks.'
    }
    $code = $p.ExitCode
    Info "Installer finished (code $code)"

    # What is really on the disk decides, not the exit code.
    $missing = @()
    if (-not (Test-Msvc))       { $missing += 'C++ compiler' }
    if (-not (Test-WindowsSdk)) { $missing += 'Windows SDK' }
    if (-not (Find-LibClang))   { $missing += 'Clang' }
    if ($missing.Count -gt 0) {
        $why = switch ($code) {
            3010    { 'Restart Windows, then run this again.' }
            1641    { 'Restart Windows, then run this again.' }
            1602    { 'The installation was cancelled. Run this again and let it finish.' }
            1618    { 'Another installation is in progress. Let it finish, then run this again.' }
            default { 'Install any pending Windows updates, restart Windows, then run this again.' }
        }
        throw "Build Tools did not install completely (code $code; still missing: $($missing -join ', ')).`n    $why"
    }
    Ok 'installed'
}

function Install-Rust {
    Step 'Step 2 of 4: Rust'
    $have = Get-RustVersion
    $fresh = $false
    if ($have -and $have -ge $MinRust) { Ok "already installed (Rust $have)"; return }

    if (-not (Find-Rustup)) {
        Info 'Downloading rustup from rust-lang.org...'
        $base = "https://static.rust-lang.org/rustup/dist/$RustArch-pc-windows-msvc/rustup-init.exe"
        $init = Join-Path $WorkDir 'rustup-init.exe'
        Get-Download $base $init
        Get-Download "$base.sha256" "$init.sha256"
        $want = ((Get-Content -LiteralPath "$init.sha256" -Raw).Trim() -split '\s+')[0]
        if ((Get-FileHash -LiteralPath $init -Algorithm SHA256).Hash -ne $want) {
            throw 'The rustup download is damaged (wrong checksum). Run this again.'
        }
        $code = Invoke-Logged $init @('-y', '--default-toolchain', 'none', '--profile', 'minimal')
        if ($code -ne 0) { throw "rustup could not be installed (code $code)." }
        $fresh = $true
    }
    $rustup = Find-Rustup
    if (-not $rustup) { throw 'rustup was installed but is not where it should be. Your antivirus may have removed it: check its history.' }

    # Asked for by its full name, so another default (GNU, nightly, an old pin) doesn't matter and isn't changed.
    for ($try = 1; $try -le 3; $try++) {
        $code = Invoke-Logged $rustup @('toolchain', 'install', $Toolchain, '--profile', 'minimal', '--no-self-update')
        if ($code -eq 0) { break }
        Warn 'the Rust download failed; trying again...'
        Start-Sleep -Seconds 5
    }
    $have = Get-RustVersion
    if (-not $have)           { throw "Rust could not be installed (code $code). Check your internet connection and run this again." }
    if ($have -lt $MinRust)   { throw "Rust $have is installed, but this project needs $MinRust or newer. Run: rustup update" }
    if ($fresh) { $null = Get-Output $rustup @('default', $Toolchain) }   # so that plain 'cargo' works afterwards
    Ok "Rust $have"
}

function Test-Repo([string]$dir) {
    return (Test-Path -LiteralPath (Join-Path $dir 'Cargo.lock')) -and (Test-Path -LiteralPath (Join-Path $dir 'crates\fx-gui\Cargo.toml'))
}

# Returns the folder to build.
function Get-Source {
    Step 'Step 3 of 4: source code'
    $here = Split-Path -Parent $env:FX_SELF
    if (Test-Repo $here) {
        Ok "using the copy this script is in, exactly as it is: $here"
        return $here
    }

    $repo = $DefaultRepo
    $git  = Get-Command git.exe -ErrorAction SilentlyContinue
    if ((Test-Repo $repo) -and $git -and (Test-Path -LiteralPath (Join-Path $repo '.git'))) {
        # Only ever moves forward on the same branch: your own commits and edits are never thrown away.
        $on = Get-Output 'git.exe' @('-C', $repo, 'rev-parse', '--abbrev-ref', 'HEAD')
        if ($on -ne $Branch) { Warn "$repo is on branch '$on', not '$Branch'; building it as it is" }
        elseif ((Invoke-Logged 'git.exe' @('-C', $repo, 'pull', '--ff-only')) -ne 0) { Warn 'could not update (offline, or you have your own changes); building it as it is' }
        else { Ok "up to date: $repo" }
        return $repo
    }
    if ((Test-Path -LiteralPath $repo) -and @(Get-ChildItem -LiteralPath $repo -Force).Count -gt 0) {
        if (Test-Repo $repo) {
            Ok "using the copy already in $repo"
            Info 'For the newest version, rename or delete that folder and run this again.'
            return $repo
        }
        throw "$repo already exists but isn't a complete copy of the project. Rename or delete that folder and run this again."
    }

    if ($git) {
        $code = Invoke-Logged 'git.exe' @('clone', '--branch', $Branch, "https://github.com/$RepoSlug.git", $repo)
        if ($code -eq 0 -and (Test-Repo $repo)) { Ok $repo; return $repo }
        Warn 'git could not download it; trying the zip instead...'
        if (Test-Path -LiteralPath $repo) { Remove-Item -LiteralPath $repo -Recurse -Force }
    }
    $zip    = Join-Path $WorkDir 'source.zip'
    $unpack = Join-Path $WorkDir 'source'
    Get-Download "https://github.com/$RepoSlug/archive/refs/heads/$Branch.zip" $zip
    if (Test-Path -LiteralPath $unpack) { Remove-Item -LiteralPath $unpack -Recurse -Force }
    Expand-Archive -LiteralPath $zip -DestinationPath $unpack
    $inner = @(Get-ChildItem -LiteralPath $unpack -Directory)[0].FullName
    if (-not (Test-Repo $inner)) { throw 'The downloaded source is not complete. Run this again.' }
    if (Test-Path -LiteralPath $repo) { Remove-Item -LiteralPath $repo -Force }   # empty: checked above
    Copy-Item -LiteralPath $inner -Destination $repo -Recurse
    Ok $repo
    return $repo
}

function Invoke-Build([string]$repo) {
    Step 'Step 4 of 4: building (the first time takes 5 to 20 minutes)'
    $release = Join-Path $repo 'target\release'
    $cli = Join-Path $release 'freexplorer-rs.exe'
    $gui = Join-Path $release 'freexplorer-rs-gui.exe'

    # Windows can't replace a program that is running.
    while (Get-Process -Name 'freexplorer-rs', 'freexplorer-rs-gui' -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $cli -or $_.Path -eq $gui -or -not $_.Path }) {
        Warn 'freeXplorer-rs is running. Close it (and unmount its drives), then press Enter.'
        $null = Read-Host
    }

    $clang = Find-LibClang
    $env:LIBCLANG_PATH = $clang
    if (Test-Path -LiteralPath (Join-Path $clang 'clang.exe')) { $env:CLANG_PATH = Join-Path $clang 'clang.exe' }
    $env:CARGO_NET_RETRY  = '10'
    $env:CARGO_TERM_COLOR = 'never'
    # Settings from other projects that would change what is built or where it ends up.
    foreach ($name in 'RUSTFLAGS', 'CARGO_ENCODED_RUSTFLAGS', 'CARGO_BUILD_RUSTFLAGS', 'CARGO_BUILD_TARGET', 'CARGO_TARGET_DIR', 'CARGO_BUILD_TARGET_DIR', 'RUSTC', 'RUSTC_WRAPPER', 'BINDGEN_EXTRA_CLANG_ARGS') {
        Remove-Item "Env:$name" -ErrorAction SilentlyContinue
    }
    Info "Clang: $clang"

    Push-Location -LiteralPath $repo
    try {
        $rustup = Find-Rustup
        $cargo  = @('run', $Toolchain, 'cargo')
        for ($try = 1; $try -le 3; $try++) {
            $code = Invoke-Logged $rustup ($cargo + @('fetch', '--locked'))
            if ($code -eq 0) { break }
            Warn 'downloading the libraries failed; trying again...'
            Start-Sleep -Seconds 5
        }
        if ($code -ne 0) { throw 'The libraries could not be downloaded. The reason is just above; if it is a network error, run this again.' }
        Info 'Near the end it goes quiet for a few minutes. That is normal: leave it running.'
        $code = Invoke-Logged $rustup ($cargo + @('build', '--release', '--locked', '--target-dir', 'target'))
        if ($code -ne 0) { throw "The build failed (code $code). The first line above that starts with 'error' says why." }
    } finally { Pop-Location }

    foreach ($exe in $cli, $gui) {
        if (-not (Test-Path -LiteralPath $exe)) { throw "The build said it worked, but $exe is not there. Your antivirus may have removed it: check its history." }
    }
    $version = Get-Output $cli @('version')
    if (-not $version) { throw "It was built, but $cli does not start. Your antivirus may be blocking it." }
    Ok "$version works"
    return $release
}

# -------------------------------------------------------------------- main ---
try {
    $null = New-Item -ItemType Directory -Force -Path $WorkDir
    try { [Console]::OutputEncoding = New-Object Text.UTF8Encoding $false } catch { }   # what git and cargo print
    Set-Content -LiteralPath $LogFile -Value "freeXplorer-rs build, $(Get-Date)" -Encoding UTF8

    # The machine's real architecture, also when this runs emulated on ARM.
    $arch = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Environment').PROCESSOR_ARCHITECTURE
    switch ($arch) {
        'AMD64' { $RustArch = 'x86_64';  $SdkArch = 'x64';   $ClangArch = 'x64';   $VcComponent = 'Microsoft.VisualStudio.Component.VC.Tools.x86.x64' }
        'ARM64' { $RustArch = 'aarch64'; $SdkArch = 'arm64'; $ClangArch = 'ARM64'; $VcComponent = 'Microsoft.VisualStudio.Component.VC.Tools.ARM64' }
        default { throw "This needs 64-bit Windows 10 or 11 (this one is $arch)." }
    }
    $Toolchain = "stable-$RustArch-pc-windows-msvc"

    Write-Host 'freeXplorer-rs: install what is needed, then build' -ForegroundColor White
    Install-CppTools
    Install-Rust
    $repo    = Get-Source
    $release = Invoke-Build $repo

    Write-Host ''
    Write-Host 'DONE. Your programs:' -ForegroundColor Green
    Write-Host "    $release\freexplorer-rs-gui.exe   (the window)"
    Write-Host "    $release\freexplorer-rs.exe       (the command line)"
    if (-not $env:FX_NOPAUSE) { Start-Process explorer.exe -ArgumentList "/select,`"$release\freexplorer-rs-gui.exe`"" }
    exit 0
} catch {
    Write-Host ''
    Write-Host "STOPPED: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host "    Full log: $LogFile"
    Add-Content -LiteralPath $LogFile -Value "STOPPED: $($_ | Out-String) $($_.ScriptStackTrace)" -Encoding UTF8 -ErrorAction SilentlyContinue
    exit 1
}
