#Requires -Version 5.1
[CmdletBinding(DefaultParameterSetName = 'Run')]
param(
    [Parameter(ParameterSetName = 'Run')]
    [ValidateNotNullOrEmpty()]
    [string]$Model = 'gemma4:e4b',

    [Parameter(ParameterSetName = 'Run')]
    [switch]$NoBrowser,

    [Parameter(Mandatory, ParameterSetName = 'List')]
    [switch]$ListModels
)

$ErrorActionPreference = 'Stop'

function Get-Executable {
    param([string]$Name, [string]$InstallHint, [string]$ToolDirectory)

    if ($ToolDirectory) {
        $portableExecutable = Join-Path $ToolDirectory $Name
        if (Test-Path -LiteralPath $portableExecutable -PathType Leaf) {
            return $portableExecutable
        }
    }

    $command = Get-Command $Name -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if (-not $command) {
        throw "$Name is missing from PATH. $InstallHint"
    }
    return $command.Source
}

function Start-ServiceProcess {
    param(
        [string]$Executable,
        [string]$Arguments,
        [string]$WorkingDirectory,
        [hashtable]$Environment = @{}
    )

    $startInfo = New-Object System.Diagnostics.ProcessStartInfo
    $startInfo.FileName = $Executable
    $startInfo.Arguments = $Arguments
    $startInfo.WorkingDirectory = $WorkingDirectory
    $startInfo.UseShellExecute = $false
    foreach ($key in $Environment.Keys) {
        $startInfo.EnvironmentVariables[$key] = $Environment[$key]
    }
    return [System.Diagnostics.Process]::Start($startInfo)
}

function Test-HttpEndpoint {
    param([string]$Url)

    try {
        $null = Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec 2
        return $true
    } catch {
        return $false
    }
}

function Wait-ForService {
    param(
        [string]$Name,
        [System.Diagnostics.Process]$Process,
        [string]$Url,
        [int]$TimeoutSeconds
    )

    $timer = [System.Diagnostics.Stopwatch]::StartNew()
    do {
        if ($Process.HasExited) {
            throw "$Name exited with code $($Process.ExitCode). Check its output above."
        }
        if (Test-HttpEndpoint $Url) {
            return
        }
        Start-Sleep -Milliseconds 350
    } while ($timer.Elapsed.TotalSeconds -lt $TimeoutSeconds)
    throw "$Name did not respond at $Url within $TimeoutSeconds seconds. Check its output above."
}

$apiUrl = 'http://127.0.0.1:5210'
$webUrl = 'http://127.0.0.1:5173'
$webDirectory = Join-Path $PSScriptRoot 'web'
$viteEntry = Join-Path $webDirectory 'node_modules/vite/bin/vite.js'
$ollama = Get-Executable 'ollama.exe' 'Install Ollama for Windows and reopen PowerShell.'

if (-not $ListModels) {
    $toolchainDirectory = Join-Path $env:LOCALAPPDATA 'EminentAi/toolchain'
    $dotnetDirectory = Join-Path $toolchainDirectory 'dotnet'
    $nodeDirectory = Join-Path $toolchainDirectory 'node'
    $dotnet = Get-Executable 'dotnet.exe' 'Install the .NET 10 SDK and reopen PowerShell.' $dotnetDirectory
    $sdkList = & $dotnet --list-sdks
    if ($LASTEXITCODE -ne 0 -or -not ($sdkList -match '^10\.')) {
        throw 'The .NET runtime alone cannot build EminentAi. Install the .NET 10 SDK, then verify it with dotnet --list-sdks.'
    }
    $node = Get-Executable 'node.exe' 'Install Node.js 22.12+ or Node.js 20.19+ and reopen PowerShell.' $nodeDirectory
    $dotnetDirectory = Split-Path -Parent $dotnet
    $nodeDirectory = Split-Path -Parent $node
    $nodeVersion = & $node --version
    if ($LASTEXITCODE -ne 0 -or $nodeVersion -notmatch '^v(\d+\.\d+\.\d+)') {
        throw 'Could not determine the installed Node.js version.'
    }
    $version = [version]$Matches[1]
    if (($version.Major -ne 20 -or $version -lt [version]'20.19.0') -and
        $version -lt [version]'22.12.0') {
        throw "Node.js $version is incompatible with this app's Vite version. Use Node.js 22.12+ or Node.js 20.19+ on the 20.x line."
    }

    $listeners = [System.Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners()
    foreach ($port in 5210, 5173) {
        if ($listeners.Port -contains $port) {
            throw "Port $port is already in use. Stop the service using it and rerun the launcher."
        }
    }

    $viteReady = $false
    if (Test-Path -LiteralPath $viteEntry -PathType Leaf) {
        # A copied or incomplete node_modules can contain Vite without its Windows dependencies.
        try {
            $null = & $node $viteEntry --version 2>&1
            $viteReady = $LASTEXITCODE -eq 0
        } catch {
            $viteReady = $false
        }
    }
    if (-not $viteReady) {
        $npm = Get-Executable 'npm.cmd' 'Install npm with Node.js and reopen PowerShell.' $nodeDirectory
        Write-Host 'Installing web dependencies from package-lock.json...'
        $previousPath = $env:Path
        Push-Location -LiteralPath $webDirectory
        try {
            $env:Path = "$nodeDirectory;$previousPath"
            & $npm ci
            if ($LASTEXITCODE -ne 0) {
                throw "npm ci failed with exit code $LASTEXITCODE."
            }
        } finally {
            $env:Path = $previousPath
            Pop-Location
        }
    }
}

$previousOllamaHost = $env:OLLAMA_HOST
$ollamaAddress = $env:EminentAi__OllamaUrl
if (-not $ollamaAddress) { $ollamaAddress = $previousOllamaHost }
if (-not $ollamaAddress) { $ollamaAddress = 'http://127.0.0.1:11434' }
if ($ollamaAddress -notmatch '^https?://') { $ollamaAddress = "http://$ollamaAddress" }
$ollamaUri = $null
if (-not [uri]::TryCreate($ollamaAddress, [UriKind]::Absolute, [ref]$ollamaUri) -or
    $ollamaUri.AbsolutePath -ne '/' -or $ollamaUri.Query -or $ollamaUri.Fragment -or $ollamaUri.UserInfo) {
    throw 'Set OLLAMA_HOST or EminentAi__OllamaUrl to an Ollama host and port, such as http://127.0.0.1:11434.'
}
$ollamaUrl = $ollamaUri.GetLeftPart([UriPartial]::Authority)
$tagsUrl = "$ollamaUrl/api/tags"

$ollamaProcess = $null
$apiProcess = $null
$webProcess = $null
try {
    $env:OLLAMA_HOST = $ollamaUrl
    if (-not (Test-HttpEndpoint $tagsUrl)) {
        if (-not $ollamaUri.IsLoopback -or $ollamaUri.Scheme -ne 'http') {
            throw "Ollama did not respond at $tagsUrl. Check that the configured server is running."
        }
        Write-Host "Starting Ollama at $ollamaUrl..."
        $ollamaProcess = Start-ServiceProcess $ollama 'serve' $PSScriptRoot
        Wait-ForService 'Ollama' $ollamaProcess $tagsUrl 30
    }

    $modelList = & $ollama list
    if ($LASTEXITCODE -ne 0) {
        throw "ollama list failed with exit code $LASTEXITCODE for $ollamaUrl."
    }
    Write-Host "Installed models at $ollamaUrl"
    $modelList | Write-Host
    if ($ListModels) { return }

    $installedModels = @($modelList | Select-Object -Skip 1 | Where-Object { $_.Trim() } |
        ForEach-Object { ($_.Trim() -split '\s+', 2)[0] })
    # Ollama stores untagged model names with the :latest tag.
    $requestedModel = $Model.Trim()
    if (($requestedModel -split '/')[-1] -notmatch ':') { $requestedModel += ':latest' }
    $selectedModel = $installedModels | Where-Object { $_ -eq $requestedModel } | Select-Object -First 1
    if (-not $selectedModel) {
        throw "Model '$Model' is missing. Run 'ollama pull $Model' against $ollamaUrl or pass -Model with an installed name."
    }

    # Keep generated MSBuild files off OneDrive and give each checkout its own build output.
    $sha256 = [System.Security.Cryptography.SHA256]::Create()
    try {
        $checkoutBytes = [System.Text.Encoding]::UTF8.GetBytes($PSScriptRoot.ToUpperInvariant())
        $checkoutId = [BitConverter]::ToString($sha256.ComputeHash($checkoutBytes)).Replace('-', '').Substring(0, 16)
    } finally {
        $sha256.Dispose()
    }
    $artifactsDirectory = Join-Path $env:TEMP "EminentAi/$checkoutId"

    Write-Host "Starting EminentAi with $selectedModel..."
    $apiArguments = 'run --project src/EminentAi.Api --artifacts-path "{0}" --urls {1}' -f $artifactsDirectory, $apiUrl
    $apiProcess = Start-ServiceProcess $dotnet $apiArguments $PSScriptRoot @{
        EminentAi__OllamaUrl = $ollamaUrl
        DOTNET_ROOT = $dotnetDirectory
        Path = "$dotnetDirectory;$nodeDirectory;$env:Path"
    }
    Wait-ForService 'EminentAi API' $apiProcess "$apiUrl/api/health" 180

    $webProcess = Start-ServiceProcess $node 'node_modules/vite/bin/vite.js --host 127.0.0.1 --port 5173 --strictPort' $webDirectory @{
        VITE_DEFAULT_MODEL = $selectedModel
        Path = "$nodeDirectory;$env:Path"
    }
    Wait-ForService 'EminentAi web UI' $webProcess $webUrl 60

    $browserUrl = 'http://localhost:5173'
    Write-Host "EminentAi is ready at $browserUrl. Press Ctrl+C to stop."
    if (-not $NoBrowser) {
        try {
            Start-Process $browserUrl
        } catch {
            Write-Warning "Could not open the browser. Open $browserUrl manually."
        }
    }

    while ($true) {
        foreach ($process in $apiProcess, $webProcess, $ollamaProcess) {
            if ($process -and $process.HasExited) {
                throw "$($process.StartInfo.FileName) exited with code $($process.ExitCode). Check its output above."
            }
        }
        Start-Sleep -Seconds 1
    }
} finally {
    $env:OLLAMA_HOST = $previousOllamaHost
    foreach ($process in $webProcess, $apiProcess, $ollamaProcess) {
        if ($process) {
            try {
                if (-not $process.HasExited) {
                    # Terminate the child tree as dotnet run and Ollama can launch workers.
                    $null = & taskkill.exe /PID $process.Id /T /F 2>&1
                    if ($LASTEXITCODE -ne 0 -and -not $process.HasExited) {
                        throw "taskkill exited with code $LASTEXITCODE."
                    }
                }
            } catch {
                if (-not $process.HasExited) {
                    Write-Warning "Could not stop process $($process.Id). $($_.Exception.Message)"
                }
            } finally {
                $process.Dispose()
            }
        }
    }
}
