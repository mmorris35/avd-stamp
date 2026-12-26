BeforeAll { . (Join-Path $PSScriptRoot 'Helpers.ps1') }
Describe 'measure: one start of the stamp'  {
    It 'twelve rounds, in turns' {
        $pwsh = (Get-Process -Id $PID).Path
        $line = 'try { $script:StampRunning = Enter-StampRunning } catch { Write-Error -Message $_.Exception.Message -ErrorAction Continue; exit 2 }'
        foreach ($k in 'today', 'without', 'name-only') {
            $dir = Join-Path $TestDrive $k; $null = New-StampCopy -To $dir
            $f = Join-Path $dir 'stamp.ps1'; $t = Get-Content -LiteralPath $f -Raw; $t.Contains($line) | Should -BeTrue
            if ($k -ceq 'without') { Set-Content -LiteralPath $f -Value $t.Replace($line, '$script:StampRunning = $null') -NoNewline }
            if ($k -ceq 'name-only') {
                $j = Join-Path $dir 'data' 'folder.json'; $r = Get-Content -LiteralPath $j -Raw | ConvertFrom-Json -AsHashtable
                $r.stamp_files.files = @(); $r.licences = @{}; $r.app = @{}; $r | ConvertTo-Json -Depth 9 | Set-Content -LiteralPath $j
            }
        }
        $inner = Join-Path $TestDrive 'inner.ps1'
        Set-Content -LiteralPath $inner -Value @'
param($Root)
. (Join-Path $Root 'lib' 'Common.ps1')
$sw = [Diagnostics.Stopwatch]::StartNew(); $null = Get-StampData 'folder'; $a = $sw.Elapsed.TotalMilliseconds
Add-Type -AssemblyName 'System.Threading.AccessControl'; $b = $sw.Elapsed.TotalMilliseconds
$m = Enter-StampRunning; $c = $sw.Elapsed.TotalMilliseconds; $m.Dispose()
$m = Enter-StampRunning; $d = $sw.Elapsed.TotalMilliseconds; $m.Dispose()
$null = Get-StampVersion; $null = Get-StampCommit; $e = $sw.Elapsed.TotalMilliseconds
'folder.json {0:0} ms, assembly {1:0}, the mark {2:0}, the mark again {3:0}, version and commit {4:0}' -f $a, ($b - $a), ($c - $b), ($d - $c), ($e - $d)
'@
        $w = New-TestWorld
        foreach ($round in 1..12) {
            $out = foreach ($k in $(if ($round % 2) { 'today', 'without', 'name-only' } else { 'name-only', 'without', 'today' })) {
                $sw = [Diagnostics.Stopwatch]::StartNew()
                $null = & $pwsh -NoProfile -NonInteractive -File (Join-Path $TestDrive $k 'stamp.ps1') plan -Values $w.values 2>&1
                '{0}={1:0.00} (exit {2})' -f $k, $sw.Elapsed.TotalSeconds, $LASTEXITCODE
            }
            Write-Host "MEASURE $round $($out -join '  ') | $(& $pwsh -NoProfile -NonInteractive -File $inner -Root (Join-Path $TestDrive 'today'))"
        }
    }
}
