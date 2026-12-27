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
# ⚠️ 但這**不是** 2026-12-22 那次安裝失敗的成因,別被誤導。真正的觸發條件是
# 「**一個 distro 都沒裝**」:wsl 離開碼 0、標準輸出全空 → `@()` 得到一個
# **空的** `Object[]`,對空集合呼叫 `.Trim()` 沒有元素可列舉,PowerShell 只好
# 回報集合型別本身沒有該方法而丟錯。與 **PowerShell 版本無關、與 distro 數量
# 也無關**(使用者是在 pwsh 7 上重現的,實測 `count=0`)。
# 真正守住它的是本檔最下面那個「空清單」案例,不是這裡。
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
Assert-Distro            # 多個 distro:逐行 Trim 之後仍要認得出目標 distro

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

# **一個 distro 都沒裝**(wsl 本身正常、離開碼 0、標準輸出全空)。
# 這就是 2026-12-22 使用者實際踩到的那一格:修之前 `.Trim()` 會對空集合丟
# 「[System.Object[]] 未包含名為 'Trim' 的方法」,把下面那句「請先裝 distro」
# 的指引整個吃掉。這裡要求的是**乾淨地拒絕**,而不是崩潰。
$script:DistroList = @()
$failed = $false
$err = $null
try { Assert-Distro } catch { $failed = $true; $err = "$_" }
if (-not $failed) { throw 'Preflight accepted a machine with no WSL distro installed' }
if ($err -match 'Trim') { throw "Empty distro list still crashes on member enumeration: $err" }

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
Write-Host 'PASS: PowerShell parse, WSL2 preflight (multi-distro + single + missing + empty list), WSL1/root/no-systemd rejection. No actual WSL installation performed.'
$global:LASTEXITCODE = 0
