
# FloppyLauncher.ps1
# Windows PowerShell 5.1

$Debug = $false

$PortName = "COM16"
$BaudRate = 115200
$PollIntervalSeconds = 1

$ErrorActionPreference = "Stop"

# Track only games launched by this launcher.
$script:CurrentGameAppId = $null
$script:CurrentGameProcess = $null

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


# ============================================================
# PICO COMMUNICATION
# ============================================================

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


# ============================================================
# FLOPPY SOUNDS
# ============================================================


function Invoke-FloppyInsertionSound {

    # Random number of head movements: 6–12.
    $seekCount = Get-Random -Minimum 5 -Maximum 8

    Write-Host ""
    Write-Host "Playing random floppy sounds ($seekCount seeks)..."

    try {

        for ($i = 1; $i -le $seekCount; $i++) {

            # Random track: 0–79 (80 cylinders, zero-based).
            $track = Get-Random -Minimum 0 -Maximum 80

            # Random pause: 200–500 ms.
            $delay = Get-Random -Minimum 100 -Maximum 501

            Write-Host "  Seek $i/$seekCount -> track $track, pause ${delay}ms"

            Send-PicoCommand "seek $track" 15 | Out-Null

            Start-Sleep -Milliseconds $delay
        }

    }
    catch {
        # Sound is cosmetic. Do not prevent game launching.
        Write-Warning "Floppy sound sequence failed: $($_.Exception.Message)"
    }
}



# ============================================================
# STEAM CONTROL
# ============================================================

function Stop-SteamGame {
    param(
        [Parameter(Mandatory = $true)]
        [string]$AppId
    )

    try {

        $steamKey = "HKCU:\Software\Valve\Steam"

        $steam = Get-ItemProperty -Path $steamKey -ErrorAction Stop

        $steamExe = $steam.SteamExe

        if ([string]::IsNullOrWhiteSpace($steamExe) -or
            -not (Test-Path -LiteralPath $steamExe)) {

            $steamExe = Join-Path $steam.SteamPath "steam.exe"
        }

        if (-not (Test-Path -LiteralPath $steamExe)) {
            throw "Steam executable not found."
        }

        Write-Host "Asking Steam to stop AppID $AppId..."

        # Send Steam client console command.
        # Force = 0: request normal game shutdown.
        # -ifrunning: do not start Steam if it is not running.

        Start-Process -FilePath $steamExe `
            -ArgumentList @(
                "-ifrunning",
                "+app_stop",
                $AppId,
                "0"
            ) `
            -WindowStyle Hidden | Out-Null

        Write-Host "Steam stop request sent."

    }
    catch {
        Write-Warning "Could not send stop request to Steam: $($_.Exception.Message)"
    }
}

# ============================================================
# EXE GAME CONTROL
# ============================================================

function Stop-ExeGame {

    $process = $script:CurrentGameProcess

    if ($null -eq $process) {
        return
    }

    try {

        if (-not $process.HasExited) {

            Write-Host "Stopping process PID $($process.Id)..."

            # Try graceful shutdown first.
            if ($process.CloseMainWindow()) {

                if (-not $process.WaitForExit(5000)) {
                    Write-Host "Process did not exit. Killing..."
                    $process.Kill()
                }

            }
            else {
                # No main window or graceful shutdown unavailable.
                $process.Kill()
            }

            Write-Host "Process stopped."
        }

    }
    catch {
        Write-Warning "Could not stop process: $($_.Exception.Message)"
    }
    finally {
        $script:CurrentGameProcess = $null
    }
}

# ============================================================
# GAME LAUNCH
# ============================================================

function Start-GameFromDisk {

    Write-Host ""
    Write-Host "=== NEW DISK ==="

	if (-not $Debug)	{
    # Produce mechanical sounds before reading the disk.
    Invoke-FloppyInsertionSound
	}

    # Mount can also run a filesystem check.
    $mountResponse = Send-PicoCommand "mount" 120

    if ($mountResponse -notmatch 'Mounted\.') {
        Write-Warning "Filesystem mount failed."
        return
    }

    # Read Steam AppID.

    $fileResponse = Send-PicoCommand "cat STEAMID.TXT" 30

    # Extract file contents (excluding Pico prompt and command output).
	$content = $fileResponse -replace '(?s)^.*?STEAMID\.TXT\s*', ''
	$content = $content -replace '\(\d+ bytes\)', ''
	$content = $content -replace '(?m)^\[[^\]]+\]>.*$', ''
	$content = $content.Trim()

	# Remove non-printable characters.
	$content = -join ($content.ToCharArray() | Where-Object {
    [int]$_ -ge 32 -and [int]$_ -le 126
})

    if ([string]::IsNullOrWhiteSpace($content)) {
        Write-Warning "STEAMID.TXT is empty."
        return
    }

    # Numeric value = Steam AppID.
    if ($content -match '^\d{1,10}$') {

        $appId = $content

        if ([long]$appId -le 0) {
            Write-Warning "Invalid Steam AppID."
            return
        }

        Write-Host "Steam AppID: $appId"
        Write-Host "Launching through Steam..."

        Start-Process "steam://run/$appId"

        # Remember which game we launched.
        $script:CurrentGameAppId = $appId
		$script:CurrentGameProcess = $null
		
    }
    else {

        # Non-numeric value = executable path.
        $exePath = $content

		Write-Host "DEBUG CONTENT: [$content]"
		Write-Host "DEBUG LENGTH: $($content.Length)"
		Write-Host "DEBUG HEX: $(($content.ToCharArray() | ForEach-Object { '{0:X2}' -f [int]$_ }) -join ' ')"

        Write-Host "Executable path: $exePath"
        Write-Host "Launching directly..."

        if (-not (Test-Path -LiteralPath $exePath -PathType Leaf)) {
            Write-Warning "Executable not found: $exePath"
            return
        }

		$script:CurrentGameProcess = Start-Process -FilePath $exePath -PassThru
		$script:CurrentGameAppId = $null
		Write-Host "Started process PID: $($script:CurrentGameProcess.Id)"
		
    }

    Write-Host "Launch command sent."
    Write-Host "================="
}


# ============================================================
# MAIN
# ============================================================

try {

	$scriptPath = ".\FloppyLauncher_Reboot.ps1"
	try
	{
		Start-Process powershell.exe -ArgumentList "-File $scriptPath" -Wait
	}
	catch
	{}

    Start-Sleep -Milliseconds 3000

    Write-Host "Opening $PortName..."

    $port.Open()

    # Pico may reset when DTR/RTS are asserted.
    Start-Sleep -Seconds 3
    $port.DiscardInBuffer()

    Write-Host "Connected to Pico."

    # Pico may reset when DTR/RTS are asserted.
    Start-Sleep -Seconds 3
    $port.DiscardInBuffer()

    Send-PicoCommand "select on"

    Start-Sleep -Milliseconds 200

    # Do not launch a disk already inserted at startup.
    $initialState = Get-DiskStatus

    Write-Host "Initial disk state: $initialState"
    Write-Host "Waiting for disk changes..."
    Write-Host ""

    $wasRemoved = $false

    while ($true) {

        $state = Get-DiskStatus

        # ----------------------------------------------------
        # DISK REMOVED
        # ----------------------------------------------------

        if ($state -eq "Removed") {

            if (-not $wasRemoved) {

                Write-Host ""
                Write-Host "Disk removed."

                # Close only the game launched by this launcher.
				if ($script:CurrentGameAppId) {

					Stop-SteamGame -AppId $script:CurrentGameAppId

					$script:CurrentGameAppId = $null
												}
				elseif ($script:CurrentGameProcess) {

					Stop-ExeGame		
				}
            }

            $wasRemoved = $true
        }

        # ----------------------------------------------------
        # DISK INSERTED
        # ----------------------------------------------------

        elseif ($state -eq "Inserted" -and $wasRemoved) {

            Write-Host ""
            Write-Host "Disk inserted."

            # One launch attempt per insertion.
            $wasRemoved = $false

            try {

                Start-GameFromDisk

            }
            finally {

                # Stop spindle, but keep DRIVE SELECT active.
                try {
                    Send-PicoCommand "motor off" | Out-Null
                }
                catch {
                    Write-Warning "Could not stop floppy motor: $($_.Exception.Message)"
                }
            }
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
