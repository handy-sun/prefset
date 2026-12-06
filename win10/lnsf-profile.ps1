# 将当前用户的 PowerShell Profile 与 fwh.ps1 创建为仓库配置的符号链接。
# 创建符号链接需要开发者模式或管理员权限。

$repoRoot = Split-Path -Parent $PSScriptRoot
$profileDir = Split-Path -Parent $PROFILE.CurrentUserCurrentHost

$links = @(
    @{ Path = $PROFILE.CurrentUserCurrentHost; Target = Join-Path $PSScriptRoot 'Microsoft.PowerShell_profile.ps1' }
    @{ Path = Join-Path $profileDir 'fwh.ps1'; Target = Join-Path $repoRoot 'pwsh\fwh.ps1' }
)

# 先确认所有链接目标存在，避免删掉现有 Profile 后才发现缺文件
foreach ($link in $links) {
    if (-not (Test-Path -LiteralPath $link.Target -PathType Leaf)) {
        throw "Link target not found: $($link.Target)"
    }
}

New-Item -ItemType Directory -Force -Path $profileDir | Out-Null

foreach ($link in $links) {
    if (Get-Item -LiteralPath $link.Path -Force -ErrorAction SilentlyContinue) {
        Remove-Item -LiteralPath $link.Path -Force
    }

    New-Item -ItemType SymbolicLink -Path $link.Path -Target $link.Target | Out-Null
    Write-Host "Linked $($link.Path) -> $($link.Target)"
}
