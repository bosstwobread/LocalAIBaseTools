$ErrorActionPreference = 'Stop'
$edge = Join-Path ${env:ProgramFiles(x86)} 'Microsoft\Edge\Application\msedge.exe'
$origin = 'chrome-extension://ndmbmmhddeibbojclldpaabmkcielfmj/'
$companion = Join-Path $root 'companion'
$profile = Join-Path $root 'browser'
$process = $null
$gate = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
try {
    # An inert local image keeps the load event pending until the fixture
    # finishes. No capabilities, result data or requests are served over HTTP.
    $gate.Start()
    $port = $gate.LocalEndpoint.Port
    $token = [guid]::NewGuid().ToString('N')
    $url = $origin + 'qa.html?port=' + $port + '&id=' + $token + '&mode=' + $mode
    $q = [char]34
    $flags = '--headless --dump-dom --no-first-run --no-default-browser-check --user-data-dir=' +
        $q + $profile + $q + ' --load-extension=' + $q + $companion + $q + ' ' + $url
    $info = [Diagnostics.ProcessStartInfo]::new($edge, $flags)
    $info.UseShellExecute = $false
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $process = [Diagnostics.Process]::Start($info)
    $html = $process.StandardOutput.ReadToEndAsync()
    $stderr = $process.StandardError.ReadToEndAsync()
    $timeout = if ($mode -eq 'live') { 150000 } else { 35000 }
    $timer = [Diagnostics.Stopwatch]::StartNew()
    while (!$process.HasExited -and $timer.ElapsedMilliseconds -lt $timeout) {
        if (!$gate.Pending()) { Start-Sleep -Milliseconds 100; continue }
        $socket = $gate.AcceptTcpClient()
        try {
            $stream = $socket.GetStream()
            $stream.ReadTimeout = 1500
            $buf = [byte[]]::new(2048)
            $line = [Text.Encoding]::ASCII.GetString($buf, 0, $stream.Read($buf, 0, $buf.Length))
            if ($line -match ('\r\nHost: 127\.0\.0\.1:' + $port + '\r\n') -and
                $line -match ('^GET /' + $token + '/HOLD HTTP/1\.1\r\n')) {
                [void]$process.WaitForExit([int][Math]::Max(1L, $timeout - $timer.ElapsedMilliseconds))
            }
        } catch [IO.IOException] { } finally { $socket.Dispose() }
    }
    if (!$process.HasExited) { throw 'Fixture timeout' }
    $result = $html.GetAwaiter().GetResult()
    if ($result -cnotmatch '<title>RESULT_([A-Z_]{1,56})</title>') { throw 'Missing fixture result' }
    $status = $Matches[1]
    Write-Output ('Edge OnlineSubtitle ' + $status)
    $success = if ($mode -eq 'live') { 'PASS_VIDEO_CAPTIONS_WORD' } else { 'PASS_STATUS' }
    if ($status -cne $success) { throw 'Browser test failed' }
} finally {
    $gate.Stop()
    if ($process -and !$process.HasExited) {
        $child = Get-CimInstance Win32_Process -Filter ('ProcessId=' + $process.Id)
        if ($child.ExecutablePath -eq $edge -and $child.CommandLine.Contains($profile)) {
            $process.Kill()
            [void]$process.WaitForExit(5000)
        }
    }
}
