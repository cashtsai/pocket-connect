$ErrorActionPreference = 'Stop'
$path = Join-Path $PSScriptRoot '../windows/Pocket-Connect.ps1'
$tokens = $null
$errors = $null
[System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path $path), [ref]$tokens, [ref]$errors) | Out-Null
if ($errors.Count -gt 0) { throw ($errors | Out-String) }
. $path -Action Install

# Execute the actual Windows preflight against controlled native-command results.
$script:Mode = 'valid'

# 真實 `wsl --list --quiet` 的輸出是 UTF-16(字元間夾 NUL)且**一行一個 distro**。
# 這支 helper 照著造,所以測試會真的走到 NUL 剝除 + 逐行 Trim 的路徑。
function script:New-WslListLine([string]$name) {
    (($name.ToCharArray() | ForEach-Object { "$_`0" }) -join '') + "`r"
}

# 給兩個 distro,因為真實機器常常不只一個(Docker Desktop 自帶 `docker-desktop`)。
#
# ⚠️ 但要知道這**不是** 2026-12-22 那次安裝失敗的成因,別被誤導:真正的原因是
# `Assert-Distro` 當時對集合呼叫 `.Trim()`,而方法的成員列舉是 PowerShell 7
# 才有的能力。`Install.cmd` 跑的是 `powershell.exe`(Windows PowerShell 5.1),
# 在那裡必炸 —— 與 distro 數量無關,**那條路徑從來沒有成功過**。
#
# 這支測試跑在 pwsh 7 上時**抓不到那一類錯誤**(7 會自動列舉、悄悄放行)。
# 要真正守住,CI 必須在 Windows 上用 `powershell.exe` 跑一次這支測試;
# 只跑 pwsh 7 等於沒測到安裝程式真正會遇到的直譯器。
$script:DistroList = @(
    (New-WslListLine 'Ubuntu-24.04'),
    (New-WslListLine 'docker-desktop')
)
function wsl.exe {
    $global:LASTEXITCODE = 0
    if ($args[0] -eq '--list') { return $script:DistroList }
    $command = $args[3]
    if ($command -eq 'uname') {
        if ($script:Mode -eq 'wsl1') { return '4.4.0-microsoft' }
        return '6.6.87.2-microsoft-standard-WSL2'
    }
    if ($command -eq 'id') {
        if ($script:Mode -eq 'root') { return '0' }
        return '1000'
    }
    if ($command -eq 'systemctl') {
        if ($script:Mode -eq 'no-systemd') { $global:LASTEXITCODE = 1 }
        return
    }
    throw "Unexpected command in test: $args"
}
Assert-Distro            # 多個 distro(這一行就是迴歸測試:修之前會在 .Trim() 炸掉)

# 只有一個 distro —— PowerShell 解包成純量字串的那條路徑,別為了修陣列而弄壞它。
$script:DistroList = @((New-WslListLine 'Ubuntu-24.04'))
Assert-Distro

# 目標 distro 不在清單裡 → 必須明確拒絕,不能因為比對方式改了就放行。
$script:DistroList = @(
    (New-WslListLine 'docker-desktop'),
    (New-WslListLine 'Ubuntu-22.04')
)
$failed = $false
try { Assert-Distro } catch { $failed = $true }
if (-not $failed) { throw 'Preflight accepted a machine without the requested distro' }
$script:DistroList = @(
    (New-WslListLine 'Ubuntu-24.04'),
    (New-WslListLine 'docker-desktop')
)

foreach ($mode in @('wsl1', 'root', 'no-systemd')) {
    $script:Mode = $mode
    $failed = $false
    try { Assert-Distro } catch { $failed = $true }
    if (-not $failed) { throw "Preflight accepted invalid state: $mode" }
}
Write-Host 'PASS: PowerShell parse, WSL2 preflight (multi-distro + single + missing), WSL1/root/no-systemd rejection. No actual WSL installation performed.'
$global:LASTEXITCODE = 0
