# Regression test: MO2Headless removes its own .mo2-headless-stage-<tx>
# scratch directory after a commit and after a complete rollback (0.2.3).
# 0.2.2 and earlier leave one per mod-install/mod-stage (178 leftovers held
# 16.9 GiB on the production instance).
#
#   pwsh -NoProfile -File stage_cleanup_test.ps1 -Controller <build>\MO2Headless.exe
#
# Uses a disposable instance under %TEMP% (--root), never a real one. Exit 0 =
# all checks passed; 1 = at least one failed (each failure is printed).
[CmdletBinding()]
param([Parameter(Mandatory)] [string] $Controller)

$ErrorActionPreference = 'Stop'
$work = Join-Path ([IO.Path]::GetTempPath()) ('mo2h-stage-test-' + [guid]::NewGuid().ToString('N'))
$root = Join-Path $work 'instance'
$game = Join-Path $work 'game'
$fixtures = Join-Path $work 'fixtures'
$failures = [Collections.Generic.List[string]]::new()

function Invoke-Mo2h {
    param([switch] $AllowFailure, [Parameter(ValueFromRemainingArguments)] [string[]] $Arguments)
    $text = & $Controller '--root' $root @Arguments 2>&1
    $code = $LASTEXITCODE
    $json = ($text | Select-Object -Last 1) | ConvertFrom-Json -ErrorAction SilentlyContinue
    if (-not $AllowFailure -and ($code -ne 0 -or -not $json.ok)) {
        throw "MO2Headless $($Arguments -join ' ') failed ($code): $text"
    }
    return [pscustomobject]@{ Code = $code; Json = $json }
}
$script:seen = @()
function Get-Stages {
    # stage directories created since the previous call (each step is checked alone)
    $now = @(Get-ChildItem -LiteralPath $root -Force -Directory -Filter '.mo2-headless-stage-*' -ErrorAction SilentlyContinue |
        ForEach-Object Name)
    $new = @($now | Where-Object { $script:seen -notcontains $_ })
    $script:seen = $now
    return $new
}
function Check([string] $name, [bool] $ok, [string] $detail = '') {
    if ($ok) { "PASS  $name" } else { "FAIL  $name $detail"; $failures.Add($name) }
}

try {
    New-Item -ItemType Directory -Force -Path (Join-Path $game 'Data') | Out-Null
    New-Item -ItemType Directory -Force -Path $root | Out-Null   # the instance lock lives in the root
    Set-Content -LiteralPath (Join-Path $game 'Data\Skyrim.esm') -Value 'fixture'
    # wrapped archive: one packaging wrapper the controller unwraps
    $wrapped = Join-Path $fixtures 'wrapped'
    New-Item -ItemType Directory -Force -Path (Join-Path $wrapped 'Wrapper') | Out-Null
    Set-Content -LiteralPath (Join-Path $wrapped 'Wrapper\Wrapped.esp') -Value 'fixture'
    $wrappedZip = Join-Path $fixtures 'wrapped.zip'
    Compress-Archive -Path (Join-Path $wrapped '*') -DestinationPath $wrappedZip
    # FOMOD archive installed through a plan: the full extraction stays behind in 0.2.2
    $fomod = Join-Path $fixtures 'fomod'
    New-Item -ItemType Directory -Force -Path (Join-Path $fomod 'fomod'), (Join-Path $fomod 'Base'), (Join-Path $fomod 'Unused') | Out-Null
    Set-Content -LiteralPath (Join-Path $fomod 'fomod\ModuleConfig.xml') -Value '<config />'
    Set-Content -LiteralPath (Join-Path $fomod 'Base\Planned.esp') -Value 'fixture'
    Set-Content -LiteralPath (Join-Path $fomod 'Unused\big.bin') -Value ('x' * 65536)
    $fomodZip = Join-Path $fixtures 'fomod.zip'
    Compress-Archive -Path (Join-Path $fomod '*') -DestinationPath $fomodZip
    $plan = Join-Path $fixtures 'plan.json'
    @{ schemaVersion = 1; mappings = @(@{ source = 'Base'; destination = '.' }) } |
        ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $plan
    $plain = Join-Path $fixtures 'plain'
    New-Item -ItemType Directory -Force -Path $plain | Out-Null
    Set-Content -LiteralPath (Join-Path $plain 'Plain.esp') -Value 'fixture'

    Invoke-Mo2h init $game | Out-Null
    "controller: $(& $Controller --version)"

    $r = Invoke-Mo2h mod-install $wrappedZip 'Wrapped' '--enable'
    $new = Get-Stages; Check 'mod-install (wrapped archive) leaves no stage' ($new.Count -eq 0) "($($new -join ', '))"
    Check 'mod-install reports stageRemoved' ($null -ne $r.Json.PSObject.Properties['stageRemoved'] -and @($r.Json.stageRemoved).Count -eq 1)
    Check 'mod-install content installed' (Test-Path -LiteralPath (Join-Path $root 'mods\Wrapped\Wrapped.esp'))

    $r = Invoke-Mo2h mod-install $fomodZip 'Planned' '--install-plan' $plan '--enable'
    $new = Get-Stages; Check 'mod-install --install-plan leaves no stage' ($new.Count -eq 0) "($($new -join ', '))"
    Check 'planned content installed, unused branch not' ((Test-Path -LiteralPath (Join-Path $root 'mods\Planned\Planned.esp')) -and
        -not (Test-Path -LiteralPath (Join-Path $root 'mods\Planned\big.bin')))

    $r = Invoke-Mo2h mod-stage $plain 'Plain' '--enable'
    $new = Get-Stages; Check 'mod-stage leaves no stage' ($new.Count -eq 0) "($($new -join ', '))"

    $r = Invoke-Mo2h mod-install $wrappedZip 'Wrapped' '--replace'
    $replaceTx = $r.Json.transaction
    $new = Get-Stages; Check 'mod-install --replace leaves no stage' ($new.Count -eq 0) "($($new -join ', '))"
    Check 'replaced mod went to recoverable trash' (@(Get-ChildItem -LiteralPath (Join-Path $root '.mo2-headless-trash') -Directory -ErrorAction SilentlyContinue).Count -eq 1)

    $r = Invoke-Mo2h -AllowFailure mod-install $fomodZip 'NoPlan'
    Check 'FOMOD without a plan fails' ($r.Code -ne 0)
    $new = Get-Stages; Check 'failed install (complete rollback) leaves no stage' ($new.Count -eq 0) "($($new -join ', '))"
    Check 'failed install left no mod' (-not (Test-Path -LiteralPath (Join-Path $root 'mods\NoPlan')))

    $r = Invoke-Mo2h profile-create 'Clone' '--clone' 'Default'
    $new = Get-Stages; Check 'profile-create --clone leaves no stage' ($new.Count -eq 0) "($($new -join ', '))"

    $r = Invoke-Mo2h -AllowFailure profile-create 'Broken' '--clone' 'NoSuchProfile'
    Check 'profile-create from a missing profile fails' ($r.Code -ne 0)
    $new = Get-Stages; Check 'failed profile-create leaves no stage' ($new.Count -eq 0) "($($new -join ', '))"

    # Rollback still works after the stage was removed: the replace's journaled
    # moves are reversed (new content back into a recreated stage path, the
    # trashed original back into mods/).
    $r = Invoke-Mo2h rollback $replaceTx
    Check 'rollback of a committed --replace after stage removal' ((Test-Path -LiteralPath (Join-Path $root 'mods\Wrapped\Wrapped.esp')) -and
        @(Get-ChildItem -LiteralPath (Join-Path $root '.mo2-headless-trash') -Directory -ErrorAction SilentlyContinue).Count -eq 0)
    $manifest = Get-Content -LiteralPath (Join-Path (Join-Path $root 'headless-journal') (Join-Path $replaceTx 'transaction.json')) -Raw | ConvertFrom-Json
    Check 'rolled-back transaction is marked' ([bool]$manifest.rolledBack)
} catch {
    "ERROR $_"
    $failures.Add('exception')
} finally {
    if (Test-Path -LiteralPath $work) {
        $links = @(Get-ChildItem -LiteralPath $work -Recurse -Force -Attributes ReparsePoint -ErrorAction SilentlyContinue)
        if ($links.Count -eq 0) { Remove-Item -LiteralPath $work -Recurse -Force }
        else { "kept $work (contains reparse points)" }
    }
}
if ($failures.Count) { "$($failures.Count) check(s) FAILED"; exit 1 }
'all checks passed'
exit 0
