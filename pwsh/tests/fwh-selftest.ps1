#Requires -Version 7.0
<#
.SYNOPSIS
    fwh 的自测脚本。

.DESCRIPTION
    在临时目录里造出别名、别名链、函数、脚本、可执行文件和符号链接，逐个断言 fwh 的输出。
    默认使用上一级目录的 fwh.ps1；也可以用 -ScriptPath 指定别的实现。

.EXAMPLE
    pwsh -NoProfile -File pwsh/tests/fwh-selftest.ps1
#>
[CmdletBinding()]
param(
    [string]$ScriptPath = (Join-Path (Split-Path -Parent (Split-Path -Parent $PSCommandPath)) "fwh.ps1")
)

$ErrorActionPreference = "Continue"
$nl = [Environment]::NewLine
$script:failures = 0

if (-not (Test-Path -LiteralPath $ScriptPath)) {
    Write-Host "FAIL: implementation not found: $ScriptPath" -ForegroundColor Red
    exit 1
}

. $ScriptPath

function Assert-Match {
    param([string]$Label, [string]$Text, [string]$Pattern)

    if ($Text -match $Pattern) {
        Write-Host "PASS: $Label" -ForegroundColor Green
    } else {
        $script:failures++
        Write-Host "FAIL: $Label" -ForegroundColor Red
        Write-Host "  expected to match: $Pattern"
        Write-Host "  actual output:"
        $Text -split "\r?\n" | ForEach-Object { Write-Host "    $_" }
    }
}

$temp = Join-Path ([System.IO.Path]::GetTempPath()) ("fwh-selftest-" + [System.Guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $temp -Force | Out-Null

try {
    # 1. 别名 -> Cmdlet
    Set-Alias -Name fwhTestAlias -Value Get-ChildItem -Scope Global
    $out = (fwh fwhTestAlias) -join $nl
    Assert-Match "alias to cmdlet" $out "\[Alias\] fwhTestAlias = Get-ChildItem"
    Assert-Match "alias resolves target" $out "\[Cmdlet\] Get-ChildItem"

    # 2. 别名链
    Set-Alias -Name fwhTestAlias2 -Value fwhTestAlias -Scope Global
    $out = (fwh fwhTestAlias2) -join $nl
    Assert-Match "alias chain" $out "-> fwhTestAlias"
    Assert-Match "alias chain ends at cmdlet" $out "\[Cmdlet\] Get-ChildItem"

    # 3. 函数（带定义位置）
    function global:fwhTestFn { param([string]$Who) "hello $Who" }
    $out = (fwh fwhTestFn) -join $nl
    Assert-Match "function header" $out "\[Function\] fwhTestFn"
    Assert-Match "function definition location" $out "fwh-selftest\.ps1:\d+"
    Assert-Match "function body" $out "param\(\[string\]"

    # 4. Cmdlet
    $out = (fwh Get-ChildItem) -join $nl
    Assert-Match "cmdlet header" $out "\[Cmdlet\] Get-ChildItem"
    Assert-Match "cmdlet module" $out "Module: Microsoft\.PowerShell\.Management"

    # 5. 可执行文件
    $out = (fwh pwsh) -join $nl
    Assert-Match "application header" $out "\[Application\] pwsh -> "

    # 6. 脚本文件
    $scriptFile = Join-Path $temp "fwh-selftest-target.ps1"
    Set-Content -LiteralPath $scriptFile -Value @('param([string]$Name)', '"hi $Name"') -Encoding utf8
    $out = (fwh $scriptFile) -join $nl
    Assert-Match "script header" $out "\[Script\] fwh-selftest-target\.ps1 -> "
    Assert-Match "script parameters" $out "Parameters: Name"

    # 7. -Source
    $src = (fwh pwsh -Source) -join ""
    Assert-Match "source for application" $src "pwsh(\.exe)?$"
    $src = (fwh fwhTestAlias -Source) -join ""
    Assert-Match "source for alias" $src "Microsoft\.PowerShell\.Management"

    # 8. 遮蔽 + -All
    function global:fwhTestShadow { "function body" }
    Set-Alias -Name fwhTestShadow -Value Get-Date -Scope Global
    $out = (fwh fwhTestShadow) -join $nl
    Assert-Match "shadow notice" $out "Also defined \(hidden by the entry above\)"
    Assert-Match "shadow lists function" $out "Function\s+"
    $out = (fwh fwhTestShadow -All) -join $nl
    Assert-Match "all shows alias" $out "\[Alias\] fwhTestShadow = Get-Date"
    Assert-Match "all shows function" $out "\[Function\] fwhTestShadow"

    # 9. 找不到的命令
    $err = (fwh fwh-selftest-not-a-command 2>&1 | Out-String)
    Assert-Match "unknown command" $err "is not recognized"

    # 10. 符号链接（没有权限就跳过）
    $pwshPath = (Get-Command pwsh).Path
    $linkPath = Join-Path $temp ("fwhtest-link" + [System.IO.Path]::GetExtension($pwshPath))
    try {
        New-Item -ItemType SymbolicLink -Path $linkPath -Target $pwshPath -ErrorAction Stop | Out-Null
        $out = (fwh $linkPath) -join $nl
        Assert-Match "symlink chain" $out "SymbolicLink -> "
        Assert-Match "symlink final target" $out "Final target: "
    } catch {
        Write-Host "SKIP: symlink ($($_.Exception.Message))" -ForegroundColor Yellow
    }

    # 11. Windows 的 .cmd 包装（scoop / npm 这类）
    if ($IsWindows) {
        $cmdFile = Join-Path $temp "fwh-selftest-shim.cmd"
        Set-Content -LiteralPath $cmdFile -Value @("@echo off", "echo hello-from-shim") -Encoding ascii
        $out = (fwh $cmdFile) -join $nl
        Assert-Match "cmd shim wrapper" $out "Wrapper: echo hello-from-shim"
    } else {
        Write-Host "SKIP: .cmd wrapper (Windows only)" -ForegroundColor Yellow
    }
}
finally {
    foreach ($name in "fwhTestAlias", "fwhTestAlias2", "fwhTestShadow") {
        Remove-Item -LiteralPath "Alias:\$name" -Force -ErrorAction SilentlyContinue
    }
    foreach ($name in "fwhTestFn", "fwhTestShadow") {
        Remove-Item -LiteralPath "Function:\$name" -Force -ErrorAction SilentlyContinue
    }
    Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:failures -gt 0) {
    Write-Host ""
    Write-Host ("RESULT: " + $script:failures + " check(s) failed") -ForegroundColor Red
    exit 1
}
Write-Host ""
Write-Host "RESULT: all fwh self-tests passed" -ForegroundColor Green
exit 0
