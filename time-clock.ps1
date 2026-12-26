# Time Clock host. Serves index.html on http://localhost:47653/, stores the data as files under
# %LOCALAPPDATA%\TimeClock, and logs workstation lock/unlock while it runs.
# Runs as a normal user: no admin rights, no install, nothing listens beyond localhost.

$ErrorActionPreference = 'Stop'
$port    = 47653
$url     = "http://localhost:$port/"
$dir     = Join-Path $env:LOCALAPPDATA 'TimeClock'
$page    = Join-Path $PSScriptRoot 'index.html'
$dataFile = Join-Path $dir 'data.json'
$logFile  = Join-Path $dir 'lock-events.csv'

New-Item -ItemType Directory -Force -Path $dir | Out-Null

# A per-user key, kept in this user's own folder. The page is served, and the API answers, only to
# requests that carry it, so another user or program on this PC cannot read or change the data
# through the port, and on a shared PC this user never opens someone else's instance.
$tokenFile = Join-Path $dir 'token'
$token     = ''
if (Test-Path $tokenFile)
{
    $token = ([IO.File]::ReadAllText($tokenFile)).Trim()
}
# An empty key (a write cut off by a crash, or a file emptied by hand) would match a request with no
# key at all, turning the check off, so a new one is made.
if ($token -eq '')
{
    $token = [guid]::NewGuid().ToString('N')
    [IO.File]::WriteAllText($tokenFile, $token)
}
$openUrl = "$($url)?k=$token"

function Write-ErrorLog([string]$message)
{
    try { Add-Content -Path (Join-Path $dir 'error.log') -Value ('{0}  {1}' -f (Get-Date).ToString('o'), $message) } catch { }
}

function Show-Error([string]$message)
{
    Write-ErrorLog $message
    (New-Object -ComObject WScript.Shell).Popup($message, 0, 'Time Clock', 16) | Out-Null
}

$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add($url)
try
{
    $listener.Start()
}
catch
{
    if ($_.Exception.InnerException -and $_.Exception.InnerException.ErrorCode -eq 183)
    {
        Start-Process $openUrl  # already running: just open the page (refused if it isn't this user's)
        exit 0
    }
    Show-Error ("Could not start the local service on port $port.`n" + $_.Exception.Message)
    exit 1
}

$map = @{
    SessionLock       = 'Lock'
    ConsoleDisconnect = 'Lock'
    RemoteDisconnect  = 'Lock'
    SessionLogoff     = 'Lock'
    SessionUnlock     = 'Unlock'
    ConsoleConnect    = 'Unlock'
    RemoteConnect     = 'Unlock'
    SessionLogon      = 'Unlock'
}

# Lock events wait here until written, so a failed write (the CSV open in Excel, say) is retried
# on the next loop instead of stopping the service.
$pending = New-Object System.Collections.Generic.List[string]
$script:writeFailing = $false
# One absence can raise several events of the same kind (SessionLock then ConsoleDisconnect when
# switching users, ConsoleConnect then SessionUnlock on return). The page would show each repeat
# as a row with a missing time, so only a change of type is logged, as the page does in browser mode.
$script:lastType = 'Unlock'

function Write-LockEvent([string]$type, [string]$reason, [datetime]$time = (Get-Date))
{
    if ($type -eq $script:lastType) { return }
    $script:lastType = $type
    $pending.Add(('{0},{1},{2}' -f $time.ToString('o'), $type, $reason))
    Save-LockEvents
}

function Save-LockEvents
{
    if ($pending.Count -eq 0) { return }
    try
    {
        Add-Content -Path $logFile -Value $pending.ToArray() -Encoding UTF8
        $pending.Clear()
        $script:writeFailing = $false
    }
    catch
    {
        if (-not $script:writeFailing)        # log once per outage, not every second
        {
            Write-ErrorLog ("Could not write $logFile, will keep retrying: " + $_.Exception.Message)
            $script:writeFailing = $true
        }
    }
}

# If the last logged event was a lock (we weren't running at the unlock), close it now so the
# gap isn't counted as locked until the next unlock.
if (Test-Path $logFile)
{
    $last = Get-Content -Path $logFile -Tail 1
    if ($last -and $last.Split(',')[1] -eq 'Lock')
    {
        $script:lastType = 'Lock'
        Write-LockEvent 'Unlock' 'ServiceStart'
    }
}

Register-ObjectEvent -InputObject ([Microsoft.Win32.SystemEvents]) -EventName SessionSwitch -SourceIdentifier TimeClockSession | Out-Null

# Logs every queued session event without blocking, then retries any write still pending.
function Read-SessionEvents
{
    foreach ($e in @(Get-Event -SourceIdentifier TimeClockSession -ErrorAction SilentlyContinue))
    {
        $reason = [string]$e.SourceEventArgs.Reason
        Remove-Event -EventIdentifier $e.EventIdentifier
        if ($map.ContainsKey($reason))
        {
            Write-LockEvent $map[$reason] $reason $e.TimeGenerated   # when it happened, not now
        }
    }
    Save-LockEvents
}

function Send-Response($ctx, [int]$status, [byte[]]$bytes, [string]$type)
{
    $ctx.Response.StatusCode = $status
    $ctx.Response.ContentType = $type
    $ctx.Response.ContentLength64 = $bytes.Length
    $ctx.Response.OutputStream.Write($bytes, 0, $bytes.Length)
}

function Send-Text($ctx, [int]$status, [string]$text, [string]$type = 'text/plain; charset=utf-8')
{
    Send-Response $ctx $status ([Text.Encoding]::UTF8.GetBytes($text)) $type
}

# True only when the text is a JSON object, the only shape the page saves. A try/catch around
# ConvertFrom-Json is not enough: Windows PowerShell 5.1 accepts '' and 'null' without an error, so
# an empty data.json would count as readable and replace the last good backup.
function Test-DataObject([string]$text)
{
    if ($null -eq $text -or -not $text.TrimStart().StartsWith('{')) { return $false }
    try { return ((ConvertFrom-Json -InputObject $text) -is [Management.Automation.PSCustomObject]) } catch { return $false }
}

Start-Process $openUrl
$running = $true

try
{
    while ($running)
    {
        # Wait on the request itself, so it is answered as soon as it arrives (Wait-Event would hold
        # it for up to its whole timeout). Lock events carry their own time, so reading them up to a
        # second late does not change what is logged.
        $task = $listener.GetContextAsync()
        while (-not $task.AsyncWaitHandle.WaitOne(1000))
        {
            Read-SessionEvents
        }
        Read-SessionEvents

        $ctx = $task.Result
        $req = $null; $path = ''
        try
        {
            $req = $ctx.Request
            $path = $req.Url.AbsolutePath

            # Reject DNS-rebinding (wrong Host) and cross-site calls (the API needs the key in a
            # custom header, which a foreign page cannot send without a CORS preflight we never
            # answer). The page itself needs the key in the address, as time-clock.cmd opens it.
            if ($req.Headers['Host'] -ne "localhost:$port")
            {
                Send-Text $ctx 403 'Forbidden'
            }
            elseif ($path -eq '/' -or $path -eq '/index.html')
            {
                if ($req.QueryString['k'] -ceq $token)
                {
                    Send-Response $ctx 200 ([IO.File]::ReadAllBytes($page)) 'text/html; charset=utf-8'
                }
                else
                {
                    Send-Text $ctx 403 'This address is missing its key, or the Time Clock running here belongs to another user. Start it with time-clock.cmd.'
                }
            }
            elseif ($path.StartsWith('/api/') -and $req.Headers['X-TimeClock'] -cne $token)
            {
                Send-Text $ctx 403 'Forbidden'
            }
            elseif ($path -eq '/api/data' -and $req.HttpMethod -eq 'GET')
            {
                $text = if (Test-Path $dataFile) { [IO.File]::ReadAllText($dataFile) } else { '{}' }
                Send-Text $ctx 200 $text 'application/json; charset=utf-8'
            }
            elseif ($path -eq '/api/data' -and $req.HttpMethod -eq 'PUT')
            {
                $reader = New-Object IO.StreamReader($req.InputStream, [Text.Encoding]::UTF8)
                $body = $reader.ReadToEnd()
                if (-not (Test-DataObject $body))
                {
                    Send-Text $ctx 400 'The data must be a JSON object.'
                    continue                            # the finally block still closes the response
                }
                # The page sends the savedAt of the copy it started from. If the file was saved
                # since (from another browser), refuse and send the file, so an old copy open in
                # another browser cannot replace newer entries. An unreadable file has no savedAt.
                $base = $req.Headers['X-TimeClock-Base']
                $current = $null
                if ($null -ne $base -and (Test-Path $dataFile))
                {
                    $text = [IO.File]::ReadAllText($dataFile)
                    $saved = $null
                    try { $saved = ($text | ConvertFrom-Json).savedAt } catch { }
                    $baseValue = 0.0
                    if ($saved -is [ValueType] -and [double]::TryParse($base, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$baseValue) -and [double]$saved -gt $baseValue)
                    {
                        $current = $text
                    }
                }
                if ($null -ne $current)
                {
                    Send-Text $ctx 409 $current 'application/json; charset=utf-8'
                }
                else
                {
                    # Write a temporary file and swap it in, so a crash mid-write cannot leave a
                    # cut-off data.json. The old file becomes data.json.bak only if it is readable,
                    # so a bad file never replaces the last good backup.
                    $tmp = "$dataFile.tmp"
                    # Flushed to disk before the swap, so a power cut just after a save cannot
                    # leave a zero-length data.json.
                    $bytes = (New-Object Text.UTF8Encoding $false).GetBytes($body)
                    $stream = [IO.File]::Open($tmp, [IO.FileMode]::Create, [IO.FileAccess]::Write, [IO.FileShare]::None)
                    try { $stream.Write($bytes, 0, $bytes.Length); $stream.Flush($true) } finally { $stream.Dispose() }
                    if (Test-Path $dataFile)
                    {
                        $good = Test-DataObject ([IO.File]::ReadAllText($dataFile))
                        $backup = if ($good) { "$dataFile.bak" } else { [NullString]::Value }   # $null would pass as ""
                        # data.json.bak holds the last good version, but the save after this one moves
                        # the (now readable) data.json over it. Keep a dated copy that no save replaces.
                        if (-not $good -and (Test-Path "$dataFile.bak"))
                        {
                            $keep = Join-Path $dir ('data.last-good-{0}.json' -f (Get-Date).ToString('yyyy-MM-dd-HHmmss'))
                            if (-not (Test-Path $keep)) { [IO.File]::Copy("$dataFile.bak", $keep) }
                        }
                        [IO.File]::Replace($tmp, $dataFile, $backup)
                    }
                    else
                    {
                        [IO.File]::Move($tmp, $dataFile)
                    }
                    Send-Text $ctx 200 'ok'
                }
            }
            elseif ($path -eq '/api/events' -and $req.HttpMethod -eq 'GET')
            {
                $text = if (Test-Path $logFile) { [IO.File]::ReadAllText($logFile) } else { '' }
                Send-Text $ctx 200 $text
            }
            elseif ($path -eq '/api/quit' -and $req.HttpMethod -eq 'POST')
            {
                Send-Text $ctx 200 'bye'
                $running = $false
            }
            else
            {
                Send-Text $ctx 404 'Not found'
            }
        }
        catch
        {
            Write-ErrorLog ("A request to the service failed ($(if ($req) { "$($req.HttpMethod) $path" } else { 'unreadable request' })): " + $_.Exception.ToString())
            try { Send-Text $ctx 500 $_.Exception.Message } catch { }
        }
        finally
        {
            # Closing a response the browser has already dropped can throw; that request is over
            # either way, so it must not end the service.
            try { $ctx.Response.Close() } catch { try { $ctx.Response.Abort() } catch { } }
        }
    }
}
catch
{
    # Anything else that escapes the loop (waiting for a request, reading lock events) ends the
    # service. The window is hidden, so record why and say so instead of exiting silently.
    Show-Error ("The Time Clock service stopped. Lock tracking and saving are off until you start it again.`n" + $_.Exception.ToString())
}
finally
{
    Unregister-Event -SourceIdentifier TimeClockSession -ErrorAction SilentlyContinue
    $listener.Stop()
}
