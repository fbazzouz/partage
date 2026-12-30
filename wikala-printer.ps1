<#
  Wikala printer reader, for the office Windows computer.

  Every 10 minutes it reads the Konica Minolta bizhub, read-only: its page counters by SNMP, its
  list of finished jobs by IPP, and its scans from its web page. When something changed, it writes a small JSON file and uploads it
  to the Supabase Storage bucket, in a folder named after the day: 2026-12-21/115930-123-PC.json.
  While the internet is down, files wait in C:\ProgramData\WikalaPrinter\outbox and are sent later,
  oldest first.

  During work hours each run also opens the app's page, so that the free host does not put it to
  sleep (it does after 15 minutes without a visit).

  Works with Windows PowerShell 5.1, built into Windows 10 and 11. Nothing to install.

  Usage, in PowerShell opened as administrator, from this folder:
    .\wikala-printer.ps1 -Once        read the printer once and show the result; uploads nothing
    .\wikala-printer.ps1 -SendNow     read the printer once, upload what changed, and stop
    .\wikala-printer.ps1 -Install     from now on, send every 10 minutes and after every start
    .\wikala-printer.ps1             keep reading every IntervalMinutes in this window (for tests)
    .\wikala-printer.ps1 -Uninstall   stop running in the background
  Settings: wikala-printer.config.json, next to this script. Upload either with S3 keys
  (S3Endpoint, S3Region, S3AccessKey, S3SecretKey) or with SupabaseUrl and a publishable SupabaseKey.
  Optional: AppUrl ("" to never open the app), AwakeFrom and AwakeTo (hours, GMT).
#>
[CmdletBinding()]
param([switch]$Once, [switch]$SendNow, [switch]$Install, [switch]$Uninstall)

$ErrorActionPreference = 'Stop'
$TaskName = 'Wikala printer'
$DataDir = Join-Path $(if ($env:ProgramData) { $env:ProgramData } else { [IO.Path]::GetTempPath() }) 'WikalaPrinter'
$Outbox = Join-Path $DataDir 'outbox'
$StateFile = Join-Path $DataDir 'state.json'
$LogFile = Join-Path $DataDir 'log.txt'
$ConfigFile = Join-Path $PSScriptRoot 'wikala-printer.config.json'
$Utf8 = New-Object System.Text.UTF8Encoding $false
$Station = [Environment]::MachineName

# ---------- background task ----------

if ($Install -or $Uninstall) {
  $me = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
  if (-not $me.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Open PowerShell as administrator for -Install or -Uninstall.'
  }
  Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
  if ($Uninstall) { Write-Host "Stopped. Files in $DataDir were kept."; return }
  if (-not (Test-Path $ConfigFile)) { throw "Create $ConfigFile first." }
  $minutes = 10
  $saved = [IO.File]::ReadAllText($ConfigFile, $Utf8) | ConvertFrom-Json
  if ($saved.IntervalMinutes) { $minutes = [int]$saved.IntervalMinutes }
  # Each run reads the printer once, uploads, and stops: Windows starts it again, even after a restart.
  $action = New-ScheduledTaskAction -Execute 'powershell.exe' `
    -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$PSCommandPath`" -SendNow"
  $every = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes $minutes)
  $boot = New-ScheduledTaskTrigger -AtStartup
  $boot.Delay = 'PT2M'  # let the network come up
  $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
    -ExecutionTimeLimit (New-TimeSpan -Minutes 10) -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 5) -MultipleInstances IgnoreNew
  Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger @($every, $boot) -Settings $settings `
    -User 'SYSTEM' -RunLevel Highest | Out-Null
  Start-ScheduledTask -TaskName $TaskName
  Write-Host "Installed: reads every $minutes min and 2 minutes after each start. Log: $LogFile"
  return
}

# ---------- settings ----------

if (-not (Test-Path $ConfigFile)) { throw "Missing settings file: $ConfigFile" }
$Config = [IO.File]::ReadAllText($ConfigFile, $Utf8) | ConvertFrom-Json
foreach ($pair in @(@('Community', 'public'), @('Bucket', 'printer'), @('IntervalMinutes', 10), @('S3Region', 'eu-west-2'))) {
  if (-not $Config.($pair[0])) { $Config | Add-Member -NotePropertyName $pair[0] -NotePropertyValue $pair[1] -Force }
}
# 0 and "" are choices here: only a missing setting takes the usual value.
foreach ($pair in @(@('AppUrl', 'https://wikala.onrender.com/'), @('AwakeFrom', 8), @('AwakeTo', 20))) {
  if ($null -eq $Config.($pair[0])) { $Config | Add-Member -NotePropertyName $pair[0] -NotePropertyValue $pair[1] -Force }
}
if (-not $Config.PrinterIp) { throw 'PrinterIp is missing in the settings file.' }
New-Item -ItemType Directory -Force -Path $Outbox | Out-Null
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

function Log([string]$text) {
  $line = '{0}  {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $text
  Write-Host $line
  if ((Test-Path $LogFile) -and (Get-Item $LogFile).Length -gt 1MB) { Move-Item $LogFile "$LogFile.old" -Force }
  [IO.File]::AppendAllText($LogFile, $line + "`r`n", $Utf8)
}

# ---------- SNMP v1 GET, encoded by hand so nothing needs installing ----------

function Tlv([byte]$tag, [byte[]]$value) {
  $out = New-Object System.Collections.Generic.List[byte]
  $out.Add($tag)
  $n = $value.Length
  if ($n -lt 128) { $out.Add([byte]$n) }
  elseif ($n -lt 256) { $out.Add(0x81); $out.Add([byte]$n) }
  else { $out.Add(0x82); $out.Add([byte]($n -shr 8)); $out.Add([byte]($n -band 0xFF)) }
  $out.AddRange($value)
  return , $out.ToArray()
}

function BerInt([int]$value) {
  $b = [BitConverter]::GetBytes($value)
  [Array]::Reverse($b)
  $k = 0
  while ($k -lt 3 -and $b[$k] -eq 0 -and $b[$k + 1] -lt 0x80) { $k++ }
  return , ([byte[]]$b[$k..3])
}

function BerOid([string]$oid) {
  $parts = @($oid.Trim('.').Split('.') | ForEach-Object { [long]$_ })
  $out = New-Object System.Collections.Generic.List[byte]
  $out.Add([byte](40 * $parts[0] + $parts[1]))
  for ($i = 2; $i -lt $parts.Count; $i++) {
    $v = $parts[$i]
    $chunk = New-Object System.Collections.Generic.List[byte]
    do {
      $high = 0
      if ($chunk.Count -gt 0) { $high = 0x80 }
      $chunk.Insert(0, [byte](($v -band 0x7F) -bor $high))
      $v = $v -shr 7
    } while ($v -gt 0)
    $out.AddRange($chunk)
  }
  return , $out.ToArray()
}

function Join-Bytes {
  $out = New-Object System.Collections.Generic.List[byte]
  foreach ($part in $args) { $out.AddRange([byte[]]$part) }
  return , $out.ToArray()
}

# One TLV at $pos: its tag, its value bytes, and where the next one starts.
function ReadTlv([byte[]]$buf, [int]$pos) {
  $tag = $buf[$pos]
  $len = [int]$buf[$pos + 1]
  $start = $pos + 2
  if ($len -band 0x80) {
    $count = $len -band 0x7F
    $len = 0
    for ($i = 0; $i -lt $count; $i++) { $len = ($len -shl 8) + $buf[$start + $i] }
    $start += $count
  }
  $value = New-Object byte[] $len
  if ($len -gt 0) { [Array]::Copy($buf, $start, $value, 0, $len) }
  return @{ Tag = $tag; Value = $value; Next = $start + $len }
}

function BerNumber([byte[]]$b, [bool]$signed) {
  [long]$n = 0
  if ($signed -and $b.Length -gt 0 -and $b[0] -ge 0x80) { $n = -1 }
  foreach ($x in $b) { $n = ($n -shl 8) -bor $x }
  return $n
}

$script:RequestId = Get-Random -Minimum 1000 -Maximum 1000000

# A number, the bytes of a text, or $null when the printer has no such value.
function SnmpGet([string]$oid) {
  $script:RequestId++
  $varbind = Tlv 0x30 (Join-Bytes (Tlv 0x06 (BerOid $oid)) ([byte[]](0x05, 0x00)))
  $pdu = Tlv 0xA0 (Join-Bytes (Tlv 0x02 (BerInt $script:RequestId)) (Tlv 0x02 (BerInt 0)) (Tlv 0x02 (BerInt 0)) (Tlv 0x30 $varbind))
  $message = Tlv 0x30 (Join-Bytes (Tlv 0x02 (BerInt 0)) (Tlv 0x04 ([Text.Encoding]::ASCII.GetBytes($Config.Community))) $pdu)

  $udp = New-Object System.Net.Sockets.UdpClient
  try {
    $udp.Client.ReceiveTimeout = 3000
    $udp.Connect($Config.PrinterIp, 161)
    $answer = $null
    for ($try = 1; $try -le 2 -and $null -eq $answer; $try++) {
      [void]$udp.Send($message, $message.Length)
      $from = New-Object System.Net.IPEndPoint ([Net.IPAddress]::Any), 0
      try { $answer = $udp.Receive([ref]$from) } catch { if ($try -eq 2) { throw "The printer did not answer SNMP at $($Config.PrinterIp)." } }
    }
  } finally { $udp.Close() }

  $body = (ReadTlv $answer 0).Value
  $version = ReadTlv $body 0
  $community = ReadTlv $body $version.Next
  $response = (ReadTlv $body $community.Next).Value
  $id = ReadTlv $response 0
  $status = ReadTlv $response $id.Next
  if ((BerNumber $status.Value $false) -ne 0) { return $null }   # noSuchName
  $index = ReadTlv $response $status.Next
  $list = ReadTlv $response $index.Next
  $pair = (ReadTlv $list.Value 0).Value
  $name = ReadTlv $pair 0
  $value = ReadTlv $pair $name.Next
  switch ($value.Tag) {
    0x02 { return (BerNumber $value.Value $true) }
    { $_ -in 0x41, 0x42, 0x43, 0x46 } { return (BerNumber $value.Value $false) }
    0x04 { return , $value.Value }
    default { return $null }
  }
}

$Counters = [ordered]@{
  total       = '1.3.6.1.4.1.18334.1.1.1.5.7.2.1.1.0'
  copy_black  = '1.3.6.1.4.1.18334.1.1.1.5.7.2.2.1.5.1.1'
  print_black = '1.3.6.1.4.1.18334.1.1.1.5.7.2.2.1.5.1.2'
  copy_color  = '1.3.6.1.4.1.18334.1.1.1.5.7.2.2.1.5.2.1'
  print_color = '1.3.6.1.4.1.18334.1.1.1.5.7.2.2.1.5.2.2'
  scans       = '1.3.6.1.4.1.18334.1.1.1.5.7.2.1.5.0'
  sheets      = '1.3.6.1.4.1.18334.1.1.1.5.7.2.1.9.0'   # sheets of paper used
  duplex      = '1.3.6.1.4.1.18334.1.1.1.5.7.2.1.3.0'   # of which printed on both sides
}

# Konica paper size codes: 0x1nn is the A series, 0x2nn the B series.
$PaperSizes = @{ 259 = 'A3'; 260 = 'A4'; 261 = 'A5'; 516 = 'B4'; 517 = 'B5'; 518 = 'B6' }

function Read-Counters {
  $values = [ordered]@{}
  foreach ($key in $Counters.Keys) {
    $v = SnmpGet $Counters[$key]
    if ($v -is [long] -and $v -ge 0) { $values[$key] = $v } else { $values[$key] = $null }
  }
  if ($null -eq $values.total) { throw 'The printer gave no page counter.' }
  # Sheets used per paper size, from the printer's size table.
  for ($row = 1; $row -le 16; $row++) {
    $code = SnmpGet "1.3.6.1.4.1.18334.1.1.1.5.7.2.4.1.4.1.$row"
    if ($code -isnot [long]) { break }
    $count = SnmpGet "1.3.6.1.4.1.18334.1.1.1.5.7.2.4.1.5.1.$row"
    $name = $PaperSizes[[int]$code]
    if (-not $name) { $name = "size$code" }
    if ($count -is [long] -and $count -ge 0) { $values["paper_$name"] = $count }
  }
  return $values
}

# When the printer started the job, by the printer's own clock (Job Monitoring MIB, attribute 193).
function Read-JobTime([int]$jobId) {
  try { $b = SnmpGet "1.3.6.1.4.1.2699.1.1.1.4.1.1.4.1.$jobId.193.1" } catch { return $null }
  if ($b -isnot [byte[]] -or $b.Length -lt 7) { return $null }
  return '{0:D4}-{1:D2}-{2:D2}T{3:D2}:{4:D2}:{5:D2}' -f ($b[0] * 256 + $b[1]), $b[2], $b[3], $b[4], $b[5], $b[6]
}

# The printer's own clock (HOST-RESOURCES-MIB hrSystemDate), to correct the job times above.
function Read-PrinterClock {
  try { $b = SnmpGet '1.3.6.1.2.1.25.1.2.0' } catch { return $null }
  if ($b -isnot [byte[]] -or $b.Length -lt 7) { return $null }
  return '{0:D4}-{1:D2}-{2:D2}T{3:D2}:{4:D2}:{5:D2}' -f ($b[0] * 256 + $b[1]), $b[2], $b[3], $b[4], $b[5], $b[6]
}

# ---------- toner, trays and errors (Printer MIB, HOST-RESOURCES-MIB) ----------

function SnmpText($v) {
  if ($v -is [byte[]]) { return ([Text.Encoding]::ASCII.GetString($v)).Trim([char]0).Trim() }
  return $null
}

function Read-Status {
  $supplies = New-Object System.Collections.ArrayList
  for ($i = 1; $i -le 24; $i++) {
    $name = SnmpText (SnmpGet "1.3.6.1.2.1.43.11.1.1.6.1.$i")
    if (-not $name) { break }
    [void]$supplies.Add([ordered]@{
        name  = $name                                          # Toner (Cyan), Drum Cartridge (Black)...
        max   = (SnmpGet "1.3.6.1.2.1.43.11.1.1.8.1.$i")
        level = (SnmpGet "1.3.6.1.2.1.43.11.1.1.9.1.$i")       # -3: some left, -2: unknown
      })
  }
  $trays = New-Object System.Collections.ArrayList
  for ($i = 1; $i -le 12; $i++) {
    $name = SnmpText (SnmpGet "1.3.6.1.2.1.43.8.2.1.13.1.$i")
    if (-not $name) { continue }
    [void]$trays.Add([ordered]@{
        name   = $name
        max    = (SnmpGet "1.3.6.1.2.1.43.8.2.1.9.1.$i")
        level  = (SnmpGet "1.3.6.1.2.1.43.8.2.1.10.1.$i")      # sheets; -3: some, 0: empty
        feed   = (SnmpGet "1.3.6.1.2.1.43.8.2.1.4.1.$i")       # paper size, in micrometres
        across = (SnmpGet "1.3.6.1.2.1.43.8.2.1.5.1.$i")
      })
  }
  $errors = SnmpGet '1.3.6.1.2.1.25.3.5.1.2.1'                # hrPrinterDetectedErrorState bits
  return [ordered]@{
    state    = (SnmpGet '1.3.6.1.2.1.25.3.5.1.1.1')            # 3 idle, 4 printing, 5 warming up
    errors   = @($(if ($errors -is [byte[]]) { $errors | ForEach-Object { [int]$_ } }))
    supplies = $supplies
    trays    = $trays
  }
}

# ---------- IPP Get-Jobs ----------

function Add-U16($list, [int]$n) { $list.Add([byte]($n -shr 8)); $list.Add([byte]($n -band 0xFF)) }

function Add-IppAttribute($list, [byte]$tag, [string]$name, [string]$text) {
  $nameBytes = $Utf8.GetBytes($name)
  $valueBytes = $Utf8.GetBytes($text)
  $list.Add($tag)
  Add-U16 $list $nameBytes.Length
  $list.AddRange([byte[]]$nameBytes)
  Add-U16 $list $valueBytes.Length
  $list.AddRange([byte[]]$valueBytes)
}

function Read-Jobs {
  $uri = "ipp://$($Config.PrinterIp):631/ipp"
  $req = New-Object System.Collections.Generic.List[byte]
  $req.AddRange([byte[]](0x01, 0x01, 0x00, 0x0A, 0x00, 0x00, 0x00, 0x01, 0x01))   # IPP 1.1, Get-Jobs
  Add-IppAttribute $req 0x47 'attributes-charset' 'utf-8'
  Add-IppAttribute $req 0x48 'attributes-natural-language' 'en'
  Add-IppAttribute $req 0x45 'printer-uri' $uri
  Add-IppAttribute $req 0x42 'requesting-user-name' 'wikala'
  Add-IppAttribute $req 0x44 'which-jobs' 'completed'
  Add-IppAttribute $req 0x44 'requested-attributes' 'job-id'
  foreach ($more in 'job-name', 'job-originating-user-name', 'job-state', 'copies') { Add-IppAttribute $req 0x44 '' $more }
  $req.Add(0x03)

  $web = New-Object System.Net.WebClient
  $web.Headers.Add('Content-Type', 'application/ipp')
  $res = $web.UploadData("http://$($Config.PrinterIp):631/ipp", 'POST', $req.ToArray())
  $status = $res[2] * 256 + $res[3]
  if ($status -gt 0xFF) { throw ('The printer refused the job list (IPP status 0x{0:X4}).' -f $status) }

  $jobs = New-Object System.Collections.ArrayList
  $job = $null; $group = 0; $last = ''; $pos = 8
  while ($pos -lt $res.Length) {
    $tag = $res[$pos]; $pos++
    if ($tag -eq 0x03) { break }
    if ($tag -lt 0x10) {
      $group = $tag
      if ($tag -eq 0x02) { $job = @{}; [void]$jobs.Add($job) }
      continue
    }
    $nameLength = $res[$pos] * 256 + $res[$pos + 1]; $pos += 2
    $name = $Utf8.GetString($res, $pos, $nameLength); $pos += $nameLength
    $valueLength = $res[$pos] * 256 + $res[$pos + 1]; $pos += 2
    $start = $pos; $pos += $valueLength
    if ($group -ne 0x02) { continue }
    if ($nameLength -eq 0) { $name = $last } else { $last = $name }
    if ($tag -eq 0x21 -or $tag -eq 0x23) {
      $number = [long]0
      for ($i = 0; $i -lt 4; $i++) { $number = $number * 256 + $res[$start + $i] }
      if ($number -ge 2147483648) { $number -= 4294967296 }
      $v = $number
    } elseif ($tag -ge 0x40 -and $tag -lt 0x50) {
      $v = $Utf8.GetString($res, $start, $valueLength)
    } else { continue }
    if (-not $job.ContainsKey($name)) { $job[$name] = $v }
  }
  return , $jobs
}

# ---------- job history of the web page: copies and pages of each job ----------

function Get-Page([string]$url, [string]$cookie) {
  $req = [System.Net.WebRequest]::Create($url)
  $req.Timeout = 30000
  $req.AllowAutoRedirect = $false
  if ($cookie) { $req.Headers.Add('Cookie', $cookie) }
  $res = $req.GetResponse()
  try {
    $stream = New-Object System.IO.MemoryStream
    $res.GetResponseStream().CopyTo($stream)
    return @{ Body = $Utf8.GetString($stream.ToArray()); SetCookie = [string]$res.Headers['Set-Cookie'] }
  } finally { $res.Close() }
}

function Read-History {
  # The printer's web page (PageScope Web Connection) keeps, for each of its last jobs, the number
  # of copies and the pages of the original. Reading it as the public user needs a session first.
  # The cookies are written by hand: Windows PowerShell 5.1 does not send cookies set for an IP address.
  $base = "http://$($Config.PrinterIp)"
  $first = Get-Page "$base/wcd/index.html?access=JOB_DON" ''
  if ($first.SetCookie -notmatch '(?:^|[;,]\s*)ID=([^;,\s]+)') { throw 'the printer gave no session' }
  $page = Get-Page "$base/wcd/job_history.xml" "ID=$($Matches[1]); vm=Html; usr=J_DON"
  if ($page.Body -notmatch '<JobHistoryList') { throw 'the printer sent its start page instead of the job history' }
  [xml]$doc = $page.Body.TrimStart([char]0xFEFF)
  $jobs = @{}
  foreach ($h in $doc.SelectNodes('//JobHistoryList/JobHistory')) {
    $id = [long]$h.JobID
    $copies = $h.SelectSingleNode('JobNumber/CopyNumber')
    $pages = $h.SelectSingleNode('JobNumber/DocumentNumber')
    $made = $h.SelectSingleNode('JobTime/CreateTime')
    $jobs[$id] = [ordered]@{
      type   = [string]$h.SelectSingleNode('KindOfJob/JobType').InnerText   # Print (prints and copies), Send (scans)
      result = [string]$h.SelectSingleNode('JobResult/Result').InnerText    # End, UserCanceled...
      copies = $(if ($copies) { [int]$copies.InnerText } else { $null })
      pages  = $(if ($pages) { [int]$pages.InnerText } else { $null })     # of the original, for one copy
      name   = [string]$h.SelectSingleNode('JobCommonMode/JobName').InnerText
      to     = [string]$h.SelectSingleNode('Destination').InnerText         # where a scan was sent
      time   = $(if ($made) { '{0:D4}-{1:D2}-{2:D2}T{3:D2}:{4:D2}:00' -f [int]$made.Year, [int]$made.Month, [int]$made.Day, [int]$made.Hour, [int]$made.Minute } else { $null })
    }
  }
  return $jobs
}

# ---------- state, outbox, upload ----------

function Load-State {
  if (Test-Path $StateFile) {
    $s = [IO.File]::ReadAllText($StateFile, $Utf8) | ConvertFrom-Json
    $counters = $null
    if ($s.counters) {
      $counters = [ordered]@{}
      foreach ($p in $s.counters.PSObject.Properties) { $counters[$p.Name] = $p.Value }
    }
    return @{ counters = $counters; seen = @($s.seen | ForEach-Object { [long]$_ }); status = [string]$s.status }
  }
  return @{ counters = $null; seen = @(); status = '' }
}

function Save-State($state) {
  $json = [ordered]@{ counters = $state.counters; seen = @($state.seen); status = $state.status } | ConvertTo-Json -Depth 4
  [IO.File]::WriteAllText("$StateFile.tmp", $json, $Utf8)
  Move-Item "$StateFile.tmp" $StateFile -Force
}

function Hex([byte[]]$bytes) { return ([BitConverter]::ToString($bytes) -replace '-', '').ToLower() }
function Sha256Hex([byte[]]$bytes) { return Hex ([Security.Cryptography.SHA256]::Create().ComputeHash($bytes)) }
function Hmac([byte[]]$key, [string]$text) { return , ([Security.Cryptography.HMACSHA256]::new($key).ComputeHash($Utf8.GetBytes($text))) }

# Upload with Supabase Storage's S3 protocol, signed with AWS Signature V4.
function Send-FileS3([string]$file, [string]$path) {
  $endpoint = [Uri]$Config.S3Endpoint.TrimEnd('/')
  $segments = @($Config.Bucket) + $path.Split('/') | ForEach-Object { [Uri]::EscapeDataString($_) }
  $uriPath = $endpoint.AbsolutePath.TrimEnd('/') + '/' + ($segments -join '/')
  $body = [IO.File]::ReadAllBytes($file)
  $now = (Get-Date).ToUniversalTime()
  $stamp = $now.ToString('yyyyMMddTHHmmssZ'); $day = $now.ToString('yyyyMMdd')
  $hash = Sha256Hex $body
  $region = $Config.S3Region
  $canonical = "PUT`n$uriPath`n`nhost:$($endpoint.Authority)`nx-amz-content-sha256:$hash`nx-amz-date:$stamp`n`nhost;x-amz-content-sha256;x-amz-date`n$hash"
  $scope = "$day/$region/s3/aws4_request"
  $toSign = "AWS4-HMAC-SHA256`n$stamp`n$scope`n$(Sha256Hex $Utf8.GetBytes($canonical))"
  $key = $Utf8.GetBytes('AWS4' + $Config.S3SecretKey)
  foreach ($part in $day, $region, 's3', 'aws4_request') { $key = Hmac $key $part }
  $signature = Hex (Hmac $key $toSign)
  $web = New-Object System.Net.WebClient
  $web.Headers.Add('x-amz-date', $stamp)
  $web.Headers.Add('x-amz-content-sha256', $hash)
  $web.Headers.Add('Content-Type', 'application/json')
  $web.Headers.Add('Authorization', "AWS4-HMAC-SHA256 Credential=$($Config.S3AccessKey)/$scope, SignedHeaders=host;x-amz-content-sha256;x-amz-date, Signature=$signature")
  try {
    [void]$web.UploadData("$($endpoint.Scheme)://$($endpoint.Authority)$uriPath", 'PUT', $body)
    return $true   # sending the same file again only replaces it with the same content
  } catch [System.Net.WebException] {
    $answer = $_.Exception.Response
    if ($null -eq $answer) { Log "Upload of $path failed: $($_.Exception.Message)"; return $false }
    $text = (New-Object System.IO.StreamReader($answer.GetResponseStream())).ReadToEnd()
    Log "Upload of $path refused ($([int]$answer.StatusCode)): $text"
    return $false
  }
}

function Send-File([string]$file, [string]$path, [switch]$Replace) {
  if ($Config.S3AccessKey -and $Config.S3SecretKey -and $Config.S3Endpoint) { return Send-FileS3 $file $path }
  if (-not $Config.SupabaseUrl -or -not $Config.SupabaseKey) { return $false }
  $url = '{0}/storage/v1/object/{1}/{2}' -f $Config.SupabaseUrl.TrimEnd('/'), $Config.Bucket, $path
  $web = New-Object System.Net.WebClient
  $web.Headers.Add('apikey', $Config.SupabaseKey)
  # Older keys are JWTs (eyJ...) and go in Authorization too; newer sb_publishable_ keys do not.
  if ($Config.SupabaseKey.StartsWith('eyJ')) { $web.Headers.Add('Authorization', "Bearer $($Config.SupabaseKey)") }
  $web.Headers.Add('Content-Type', 'application/json')
  $web.Headers.Add('x-upsert', $(if ($Replace) { 'true' } else { 'false' }))
  try {
    [void]$web.UploadData($url, 'POST', [IO.File]::ReadAllBytes($file))
    return $true
  } catch [System.Net.WebException] {
    $answer = $_.Exception.Response
    if ($null -eq $answer) { Log "Upload of $path failed: $($_.Exception.Message)"; return $false }
    $text = (New-Object System.IO.StreamReader($answer.GetResponseStream())).ReadToEnd()
    if ($text -match 'Duplicate|already exists') { return $true }   # sent before: nothing to do
    Log "Upload of $path refused ($([int]$answer.StatusCode)): $text"
    return $false
  }
}

function Send-Outbox {
  foreach ($f in (Get-ChildItem $Outbox -Filter '*.json' | Sort-Object Name)) {
    $path = $f.Name -replace '__', '/'
    if (Send-File $f.FullName $path) { Remove-Item $f.FullName; Log "Sent $path" } else { break }   # keep the order
  }
}

# Every run, quiet or not, replaces one small file so the app can show when the script last ran.
function Send-LastRun([string]$problem) {
  $now = Get-Date
  $record = [ordered]@{
    station       = $Station
    ran_at        = $now.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    ran_at_local  = $now.ToString('yyyy-MM-ddTHH:mm:ss')
    problem       = $problem
    waiting       = @(Get-ChildItem $Outbox -Filter '*.json').Count
  }
  $file = Join-Path $DataDir 'last-run.json'
  [IO.File]::WriteAllText($file, ($record | ConvertTo-Json), $Utf8)
  try { [void](Send-File $file "last-run/$Station.json" -Replace) } catch { Log "Last run: $($_.Exception.Message)" }
}

# Opens the app's page during work hours. Morocco is on GMT: the UTC hour is right even when the
# time zone of this computer is not. Whatever happens here, the reading is already done and sent.
function Keep-Awake {
  if (-not $Config.AppUrl) { return }
  $hour = (Get-Date).ToUniversalTime().Hour
  if ($hour -lt [int]$Config.AwakeFrom -or $hour -ge [int]$Config.AwakeTo) { return }
  try {
    $req = [System.Net.WebRequest]::Create($Config.AppUrl)
    $req.Timeout = 90000   # waking up takes about a minute
    $req.UserAgent = 'printer-reader'
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $req.GetResponse().Close()
    if ($watch.Elapsed.TotalSeconds -gt 15) { Log ('The app was asleep: awake after {0:N0} s' -f $watch.Elapsed.TotalSeconds) }
  } catch { Log "App not reached: $($_.Exception.Message)" }
}

# ---------- one reading ----------

function Read-Printer($state) {
  $now = Get-Date
  $counters = Read-Counters
  $status = $null
  try { $status = Read-Status } catch { Log "Status: $($_.Exception.Message)" }
  $statusText = $(if ($status) { $status | ConvertTo-Json -Depth 4 -Compress } else { '' })
  try { $jobs = Read-Jobs } catch { Log "Job list: $($_.Exception.Message)"; $jobs = @() }
  $history = @{}
  try { $history = Read-History } catch { Log "Job history: $($_.Exception.Message)" }

  $seen = New-Object 'System.Collections.Generic.HashSet[long]'
  foreach ($id in $state.seen) { [void]$seen.Add($id) }
  $new = New-Object System.Collections.ArrayList
  foreach ($j in ($jobs | Sort-Object { $_['job-id'] })) {
    $id = [long]$j['job-id']
    if (-not $id -or $seen.Contains($id)) { continue }
    $user = [string]$j['job-originating-user-name']
    $kind = 'print'
    if ($user -eq 'COPY') { $kind = 'copy' }
    $h = $history[$id]
    [void]$new.Add([ordered]@{
        id           = $id
        kind         = $kind
        name         = [string]$j['job-name']
        user         = $user
        state        = $j['job-state']
        copies       = $(if ($h -and $h.copies) { $h.copies } else { $j['copies'] })
        pages        = $(if ($h) { $h.pages } else { $null })   # of the original; copies x pages were made
        result       = $(if ($h) { $h.result } else { $null })
        printer_time = (Read-JobTime $id)
      })
    [void]$seen.Add($id)
  }
  # Scans are only in the job history: the IPP list has prints and copies.
  foreach ($id in ($history.Keys | Sort-Object)) {
    $h = $history[$id]
    if ($h.type -ne 'Send' -or $seen.Contains($id)) { continue }
    [void]$new.Add([ordered]@{
        id           = $id
        kind         = 'scan'
        name         = $h.name
        user         = $h.to
        state        = $(if ($h.result -eq 'End') { 9 } elseif ($h.result -match 'Cancel') { 7 } else { 8 })
        copies       = 1
        pages        = $h.pages
        result       = $h.result
        printer_time = $h.time
      })
  }

  # A change of toner, paper or error is sent too, even when nothing was printed.
  $changed = $new.Count -gt 0 -or $null -eq $state.counters -or ($statusText -and $statusText -ne $state.status)
  if (-not $changed) {
    foreach ($key in $counters.Keys) { if ($counters[$key] -ne $state.counters[$key]) { $changed = $true } }
  }
  $record = [ordered]@{
    format        = 1
    station       = $Station
    read_at       = $now.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    read_at_local = $now.ToString('yyyy-MM-ddTHH:mm:ss')
    printer       = $Config.PrinterIp
    printer_clock = (Read-PrinterClock)
    counters      = $counters
    previous      = $state.counters
    jobs          = $new
    status        = $status
  }
  return @{ Changed = $changed; Record = $record; Now = $now; Ids = @($new | ForEach-Object { $_.id }); Status = $statusText }
}

function Run-Once {
  $state = Load-State
  $r = Read-Printer $state
  $json = $r.Record | ConvertTo-Json -Depth 5
  if ($Once) { Write-Host $json; return }
  if (-not $r.Changed) { return }
  $name = '{0}__{1}-{2}.json' -f $r.Now.ToString('yyyy-MM-dd'), $r.Now.ToString('HHmmss-fff'), $Station
  [IO.File]::WriteAllText((Join-Path $Outbox $name), $json, $Utf8)
  $all = @($state.seen) + $r.Ids
  if ($all.Count -gt 1000) { $all = $all[($all.Count - 1000)..($all.Count - 1)] }
  Save-State @{ counters = $r.Record.counters; seen = $all; status = $r.Status }
  Log ('Saved {0}: {1} new job(s), {2} pages in total' -f $name, $r.Ids.Count, $r.Record.counters.total)
}

if ($Once) {
  Run-Once
  Write-Host 'Read only: nothing was saved or uploaded.'
  return
}

if ($SendNow) {
  # Files read earlier still leave when the printer does not answer this time.
  $problem = $null
  try { Run-Once } catch { $problem = $_.Exception.Message; Log "Error: $problem" }
  $waiting = @(Get-ChildItem $Outbox -Filter '*.json').Count
  if ($waiting) {   # nothing new: nothing to send
    try { Send-Outbox } catch { Log "Upload error: $($_.Exception.Message)" }
    $left = @(Get-ChildItem $Outbox -Filter '*.json').Count
    if ($left) { Log "$left file(s) still waiting to be sent" } else { Log 'Done: nothing waiting.' }
  }
  Send-LastRun $problem
  Keep-Awake
  return
}

Log "Started, reading $($Config.PrinterIp) every $($Config.IntervalMinutes) min"
while ($true) {
  $problem = $null
  try { Run-Once } catch { $problem = $_.Exception.Message; Log "Error: $problem" }
  try { Send-Outbox } catch { Log "Upload error: $($_.Exception.Message)" }
  Send-LastRun $problem
  Keep-Awake
  Start-Sleep -Seconds (60 * [int]$Config.IntervalMinutes)
}
