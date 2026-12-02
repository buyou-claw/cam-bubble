#requires -Version 5.1
<#
.SYNOPSIS
  Keep the K50 wireless adb link alive by rediscovering the endpoint instead of trusting a cached IP:port.

.DESCRIPTION
  Android 11+ does not persist the "Wireless debugging" toggle across reboots or Wi-Fi reconnects, and
  `adb tcpip 5555` only sets a temporary adbd property (service.adb.tcp.port) that dies with the reboot.
  Either way the endpoint you saved last time goes stale, which looks exactly like "wireless debugging
  turned itself off".

  This script tries, in order:
    1. mDNS service _adb-tls-connect._tcp  -> official Wireless debugging, random high port every time
    2. HostIp:Port                          -> the `adb tcpip 5555` path, fixed port
  and reconnects whenever `get-state` stops returning `device`.

.PARAMETER HostIp
  Fixed fallback address. Default 192.168.31.186 (K50, see personal-devices/devices/k50.txt).

.PARAMETER Port
  Fixed fallback port. Default 5555.

.PARAMETER IntervalSec
  Recheck period. Default 30 seconds.

.PARAMETER Once
  Probe and connect a single time, print the verdict, and exit (exit 0 = device reachable).

.PARAMETER NoLoop
  Accepted for symmetry; same as -Once.

.EXAMPLE
  .\adb_keepalive.ps1 -Once

.EXAMPLE
  .\adb_keepalive.ps1 -IntervalSec 20
#>
[CmdletBinding()]
param(
    [string]$HostIp = '192.168.31.186',
    [int]$Port = 5555,
    [int]$IntervalSec = 30,
    [switch]$Once,
    [switch]$NoLoop
)

$ErrorActionPreference = 'Continue'
$adb = Join-Path $PSScriptRoot 'scrcpy-win64-v5.0.1\adb.exe'
if (-not (Test-Path $adb)) { $adb = 'adb' }

$logDir = Join-Path (Split-Path $PSScriptRoot -Parent) 'log'
if (-not (Test-Path $logDir)) { New-Item -ItemType Directory -Force -Path $logDir | Out-Null }
$log = Join-Path $logDir 'adb-keepalive.log'

function Write-Log([string]$msg) {
    $line = '{0}  {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $msg
    Write-Host $line
    Add-Content -Path $log -Value $line -Encoding UTF8
}

function Get-MdnsEndpoint {
    $out = & $adb mdns services 2>&1
    foreach ($line in $out) {
        if ($line -match '_adb-tls-connect\._tcp') {
            if ($line -match '(\d{1,3}(?:\.\d{1,3}){3}):(\d{2,5})') {
                return ('{0}:{1}' -f $Matches[1], $Matches[2])
            }
        }
    }
    return $null
}

function Test-Endpoint([string]$target) {
    $state = ((& $adb -s $target get-state 2>&1) -join ' ').Trim()
    # `get-state` prints exactly "device" when reachable; a miss prints
    # "error: device 'X' not found", which also contains the word "device".
    return ($state -eq 'device')
}

function Connect-Target([string]$target) {
    $r = (& $adb connect $target 2>&1) -join ' '
    Start-Sleep -Milliseconds 800
    if (Test-Endpoint $target) { return $true }
    Write-Log ("connect {0} -> {1}" -f $target, $r)
    return $false
}

function Invoke-Probe {
    Write-Log '--- probe ---'
    $fallback = '{0}:{1}' -f $HostIp, $Port

    # 1) already connected?
    if (Test-Endpoint $fallback) { Write-Log ("OK  {0} (state=device)" -f $fallback); return $true }

    # 2) mDNS: official Wireless debugging
    $mdns = Get-MdnsEndpoint
    if ($mdns) {
        Write-Log ("mDNS _adb-tls-connect._tcp -> {0}" -f $mdns)
        if (Test-Endpoint $mdns) { Write-Log ("OK  {0} (state=device)" -f $mdns); return $true }
        if (Connect-Target $mdns) { Write-Log ("OK  {0} (connected via mDNS)" -f $mdns); return $true }
    }
    else {
        Write-Log 'mDNS: no _adb-tls-connect._tcp advertised -> Wireless debugging toggle is most likely OFF'
    }

    # 3) fixed port (adb tcpip 5555 path)
    if (Connect-Target $fallback) { Write-Log ("OK  {0} (connected via fixed port)" -f $fallback); return $true }

    # 4) is the phone even on the network? (separates "toggle off" from "phone offline")
    $ping = Test-Connection -ComputerName $HostIp -Count 1 -Quiet -ErrorAction SilentlyContinue
    if (-not $ping) {
        Write-Log ("FAIL {0} not answering ping -> phone offline / different IP / Wi-Fi dropped" -f $HostIp)
    }
    else {
        Write-Log ("FAIL {0} answers ping but no adb endpoint -> turn Wireless debugging ON in Developer options, or re-run: adb tcpip {1}" -f $HostIp, $Port)
    }
    return $false
}

& $adb start-server 2>&1 | Out-Null

if ($Once -or $NoLoop) {
    if (Invoke-Probe) { exit 0 } else { exit 3 }
}

Write-Log ("keepalive start: host={0} port={1} interval={2}s adb={3}" -f $HostIp, $Port, $IntervalSec, $adb)
$wasUp = $false
while ($true) {
    $up = Invoke-Probe
    if ($up -and -not $wasUp) { Write-Log 'link UP' }
    if (-not $up -and $wasUp) { Write-Log 'link LOST' }
    $wasUp = $up
    Start-Sleep -Seconds $IntervalSec
}
