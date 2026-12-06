param(
    [string]$Root = 'D:\kimodo',
    [switch]$SetupOnly
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$log = Join-Path $Root 'setup-kimodo.log'
function Run([string]$Exe, [string[]]$Arguments) {
    Write-Host "Running $Exe $($Arguments -join ' ')" -ForegroundColor Cyan
    & $Exe @Arguments
    if ($LASTEXITCODE -ne 0) { throw "Command failed (exit $LASTEXITCODE): $Exe" }
}
function Find-VS {
    $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
    if (!(Test-Path $vswhere)) { return $null }
    $raw = & $vswhere -latest -products '*' -version '[16.0,18.0)' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -format json
    if (!$raw) { return $null }
    $items = @($raw | ConvertFrom-Json)
    if ($items.Count -gt 0) { return $items[0] }
    return $null
}
$transcribing = $false
try {
    if (!(Test-Path (Join-Path $Root 'motion_preview_lab\generate_previews.py'))) { throw "Missing motion-preview-lab checkout at $Root" }
    Set-Location $Root
    Start-Transcript -Path $log -Append | Out-Null
    $transcribing = $true
    $py = Join-Path $Root '.venv\Scripts\python.exe'
    if (!(Test-Path $py)) { Run 'python' @('-m','venv','.venv') }
    $env:Path = "$(Split-Path $py);$env:Path"
    # Resume without reinstalling or rebuilding a healthy environment.
    & $py -c "import torch; import kimodo; import motion_correction._motion_correction; assert torch.cuda.is_available(); print(torch.cuda.get_device_name(0))"
    $installed = ($LASTEXITCODE -eq 0)
    if ($installed) {
        Write-Host 'Existing Kimodo, CUDA and native extension verified. Skipping installation.' -ForegroundColor Green
    } else {
        Run $py @('-m','pip','install','--upgrade','pip','setuptools','wheel','cmake>=3.25,<4','ninja')
        # Use the actual CMake executable, not the pip-generated Python launcher.
        # pip's isolated build environment can hide the cmake Python package from that launcher.
        $cmakeBin = & $py -c "from pathlib import Path; import cmake; print(Path(cmake.__file__).parent / 'data' / 'bin')"
        if ($LASTEXITCODE -ne 0 -or !$cmakeBin) { throw 'Could not locate the real CMake executable.' }
        $cmakeExe = Join-Path $cmakeBin 'cmake.exe'
        if (!(Test-Path $cmakeExe)) { throw "Missing CMake executable: $cmakeExe" }
        $env:Path = "$cmakeBin;$env:Path"
        Run $cmakeExe @('--version')
        Run $py @('-c',"import subprocess; subprocess.check_call(['cmake','--version'])")
        $vs = Find-VS
        if (!$vs) {
            Write-Host 'Installing Microsoft C++ Build Tools and Windows SDK. Approve the Windows installer if prompted.' -ForegroundColor Yellow
            Run 'winget' @('install','--id','Microsoft.VisualStudio.2022.BuildTools','--exact','--source','winget','--accept-package-agreements','--accept-source-agreements','--override','--wait --passive --norestart --add Microsoft.VisualStudio.Workload.VCTools --includeRecommended')
            $vs = Find-VS
            if (!$vs) { throw 'C++ Build Tools not detected. The installer may need a restart or an existing Visual Studio installation may need the Desktop development with C++ workload added.' }
        }
        # MSBuild MSB4100: an apostrophe in the Python installation path breaks
        # its AdditionalDependencies condition. Use Ninja with MSVC instead.
        $devCmd = Join-Path $vs.installationPath 'Common7\Tools\VsDevCmd.bat'
        if (!(Test-Path $devCmd)) { throw "Missing Visual Studio developer command: $devCmd" }
        $cmdLine = 'call "{0}" -arch=amd64 -host_arch=amd64 >nul && set' -f $devCmd
        $devEnv = & $env:ComSpec /d /c $cmdLine
        if ($LASTEXITCODE -ne 0) { throw 'Could not initialize the x64 MSVC build environment.' }
        foreach ($line in $devEnv) {
            if ($line -match '^([^=]+)=(.*)$') {
                [Environment]::SetEnvironmentVariable($Matches[1], $Matches[2], 'Process')
            }
        }
        $env:Path = "$cmakeBin;$(Split-Path $py);$env:Path"
        $env:CMAKE_GENERATOR = 'Ninja'
        Remove-Item Env:CMAKE_GENERATOR_PLATFORM,Env:CMAKE_GENERATOR_INSTANCE,Env:CMAKE_GENERATOR_TOOLSET -ErrorAction SilentlyContinue
        $env:CMAKE_BUILD_PARALLEL_LEVEL = '2'
        $env:CC = 'cl.exe'
        $env:CXX = 'cl.exe'
        Get-Command cl.exe, link.exe, ninja.exe -ErrorAction Stop | Select-Object Name, Source | Format-Table -AutoSize
        Run 'ninja.exe' @('--version')
        Write-Host 'Building with Ninja + MSVC, bypassing MSBuild.' -ForegroundColor Green
        & $py -c "import torch; assert torch.cuda.is_available(); print(torch.__version__, torch.cuda.get_device_name(0))"
        if ($LASTEXITCODE -ne 0) {
            Run $py @('-m','pip','install','--upgrade','torch','torchvision','--index-url','https://download.pytorch.org/whl/cu128')
        }
        Run $py @('-c','import torch; assert torch.cuda.is_available(); print(torch.__version__, torch.cuda.get_device_name(0))')
        # Build against the already installed setuptools, wheel and native CMake.
        Run $py @('-m','pip','install','--no-build-isolation','-e','.')
        Run $py @('-c','import kimodo; import motion_correction._motion_correction; print(kimodo.__file__)')
    }
    Run $py @('-m','kimodo.scripts.generate','--help')
    if ($SetupOnly) { Write-Host 'Installation verified. SetupOnly selected.' -ForegroundColor Green; return }
    $hf = Join-Path $Root '.venv\Scripts\hf.exe'
    if (!(Test-Path $hf)) { Run $py @('-m','pip','install','huggingface_hub') }
    # Never collect a token in the setup transcript.
    Stop-Transcript | Out-Null
    $transcribing = $false
    & $hf auth whoami
    if ($LASTEXITCODE -ne 0) {
        Write-Host 'Hugging Face login required. Use a read token in the official CLI; do not paste it into chat.' -ForegroundColor Yellow
        Start-Process 'https://huggingface.co/meta-llama/Meta-Llama-3-8B-Instruct'
        Start-Process 'https://huggingface.co/settings/tokens/new?tokenType=read'
        & $hf auth login
        if ($LASTEXITCODE -ne 0) { throw 'Hugging Face login failed.' }
    }
    & $py -c "from huggingface_hub import hf_hub_url, get_hf_file_metadata; get_hf_file_metadata(hf_hub_url('meta-llama/Meta-Llama-3-8B-Instruct','config.json'), token=True); print('Model access verified')"
    if ($LASTEXITCODE -ne 0) {
        Start-Process 'https://huggingface.co/meta-llama/Meta-Llama-3-8B-Instruct'
        throw 'Accept the Llama model access terms on Hugging Face and rerun the installer after approval.'
    }
    Start-Transcript -Path $log -Append | Out-Null
    $transcribing = $true
    $env:TEXT_ENCODER_DEVICE = 'cpu'
    $out = Join-Path $Root ('preview_outputs\run_' + (Get-Date -Format 'yyyyMMdd_HHmmss'))
    Run $py @('motion_preview_lab/generate_previews.py','--clip','zip_open','--output',$out,'--run')
    Write-Host "First BVH and NPZ generated in $out. Visual QA still pending." -ForegroundColor Green
    Invoke-Item $out
} catch {
    Write-Host "FAILED: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host "Setup log: $log" -ForegroundColor Yellow
    exit 1
} finally {
    if ($transcribing) { Stop-Transcript | Out-Null }
}
