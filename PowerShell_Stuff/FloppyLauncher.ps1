
# FloppyLauncher.ps1
# Windows PowerShell 5.1

$PortName = "COM16"
$BaudRate = 115200
$PollIntervalSeconds = 1

$ErrorActionPreference = "Stop"

$port = New-Object System.IO.Ports.SerialPort(
    $PortName,
    $BaudRate,
    [System.IO.Ports.Parity]::None,
    8,
    [System.IO.Ports.StopBits]::One
)

$port.DtrEnable = $true
$port.RtsEnable = $true
$port.ReadTimeout = 200
$port.WriteTimeout = 2000

function Read-PicoResponse {
    param(
        [int]$TimeoutSeconds = 10
    )

    $response = New-Object System.Text.StringBuilder
    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)

    while ([DateTime]::UtcNow -lt $deadline) {
        try {
            $character = [char]$port.ReadChar()
            [void]$response.Append($character)

            # Accept [--]>, [A:]>, [??]> and future prompt variants.
            if ([regex]::IsMatch(
                $response.ToString(),
                '\[[^\]\r\n]+\]>\s*$'
            )) {
                return $response.ToString()
            }
        }
        catch [System.TimeoutException] {
            # Continue waiting.
        }
    }

    throw "Timeout waiting for Pico response after $TimeoutSeconds seconds."
}

function Send-PicoCommand {
    param(
        [string]$Command,
        [int]$TimeoutSeconds = 10
    )

    Write-Host "Pico > $Command"

    $port.DiscardInBuffer()
    $port.Write($Command + "`r")

    $response = Read-PicoResponse -TimeoutSeconds $TimeoutSeconds

    Write-Host $response

    return $response
}

function Get-DiskStatus {
    $response = Send-PicoCommand "status"

    if ($response -match 'Disk changed:\s*YES') {
        return "Removed"
    }

    if ($response -match 'Disk changed:\s*no') {
        return "Inserted"
    }

    throw "Cannot determine disk state."
}

function Start-GameFromDisk {
    Write-Host ""
    Write-Host "=== NEW DISK ==="

    # Mount can also run a filesystem check.
    $mountResponse = Send-PicoCommand "mount" 120

    if ($mountResponse -notmatch 'Mounted\.') {
        Write-Warning "Filesystem mount failed."
        return
    }

    $fileResponse = Send-PicoCommand "cat STEAMID.TXT" 30

    $fileMatches = [regex]::Matches(
        $fileResponse,
        '(?m)^\s*(\d{1,10})\s*$'
    )

    if ($fileMatches.Count -ne 1) {
        Write-Warning "STEAMID.TXT missing or invalid."
        return
    }

    $appId = $fileMatches[0].Groups[1].Value

    if ([long]$appId -le 0) {
        Write-Warning "Invalid Steam AppID."
        return
    }

    Write-Host "Steam AppID: $appId"
    Write-Host "Launching game..."

    Start-Process "steam://run/$appId"

    Write-Host "Launch command sent."
    Write-Host "================="
}

try {
    Write-Host "Opening $PortName..."

    $port.Open()

    # Pico may reset when DTR/RTS are asserted.
    Start-Sleep -Seconds 2
    $port.DiscardInBuffer()

    Write-Host "Connected to Pico."

    # Select drive so firmware monitors the disk-change signal.
    Send-PicoCommand "select on"

    Start-Sleep -Milliseconds 200

    # Do not launch a disk that was already inserted at startup.
    $initialState = Get-DiskStatus

    Write-Host "Initial disk state: $initialState"
    Write-Host "Waiting for disk changes..."
    Write-Host ""

    $wasRemoved = $false

    while ($true) {
        $state = Get-DiskStatus

        if ($state -eq "Removed") {
            if (-not $wasRemoved) {
                Write-Host "Disk removed."
            }

            $wasRemoved = $true
        }
        elseif ($state -eq "Inserted" -and $wasRemoved) {
            Write-Host "Disk inserted."

            # One launch attempt per insertion.
            $wasRemoved = $false

			Start-GameFromDisk

			# Stop the spindle, but keep the drive selected for disk-change detection.
			Send-PicoCommand "motor off" | Out-Null
        }

        Start-Sleep -Seconds $PollIntervalSeconds
    }
}
catch {
    Write-Host ""
    Write-Host "FATAL ERROR:" -ForegroundColor Red
    Write-Host $_.Exception.Message -ForegroundColor Red
}
finally {
    if ($port.IsOpen) {
        try {
            Send-PicoCommand "select off" 5 | Out-Null
        }
        catch {
            # Ignore shutdown communication errors.
        }

        $port.Close()
    }

    Write-Host "Serial port closed."
}
