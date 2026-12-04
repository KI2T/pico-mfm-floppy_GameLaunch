$ErrorActionPreference = 'Stop'

# Change this if Windows assigns another COM port to the Pico.
$PortName = 'COM16'
$BaudRate = 115200

$port = $null
$driveSelected = $false
$exitCode = 0

function Read-PicoUntil {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Pattern,

        [int]$TimeoutSeconds = 15
    )

    $response = New-Object System.Text.StringBuilder
    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)

    while ([DateTime]::UtcNow -lt $deadline) {
        try {
            $character = [char]$port.ReadChar()
            [void]$response.Append($character)

            if ([regex]::IsMatch($response.ToString(), $Pattern)) {
                return $response.ToString()
            }
        }
        catch [System.TimeoutException] {
            # Keep waiting until the overall deadline.
        }
    }

    throw "Timeout waiting for Pico response matching: $Pattern"
}

function Read-PicoPrompt {
    param([int]$TimeoutSeconds = 15)

    return (Read-PicoUntil -Pattern '\[[^\]\r\n]+\]>\s*$' -TimeoutSeconds $TimeoutSeconds)
}

function Send-PicoCommand {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Command,

        [int]$TimeoutSeconds = 15
    )

    Write-Host "Pico > $Command" -ForegroundColor Cyan

    $port.DiscardInBuffer()
    $port.Write($Command + "`r")

    $response = Read-PicoPrompt -TimeoutSeconds $TimeoutSeconds
    Write-Host $response

    return $response
}

function Invoke-PicoFormat {
    Write-Host 'Formatting disk (quick format)...' -ForegroundColor Yellow

    $port.DiscardInBuffer()
    $port.Write("format`r")

    # The firmware explicitly asks for y/N before erasing the disk.
    $confirmation = Read-PicoUntil -Pattern '\[y/N\]\s*$' -TimeoutSeconds 15
    Write-Host $confirmation

    $port.Write("y`r")

    $response = Read-PicoPrompt -TimeoutSeconds 240
    Write-Host $response

    if ($response -notmatch 'Format complete\.') {
        throw 'Pico did not report successful formatting.'
    }

    if ($response -match 'Format error:|Mount error:' -or
        $response -notmatch 'Mounted\.') {
        throw 'Formatting or automatic mount failed.'
    }
}

function Write-SteamIdFile {
    param([string]$AppId)

    Write-Host 'Creating STEAMID.TXT...' -ForegroundColor Yellow

    $port.DiscardInBuffer()
    $port.Write("write STEAMID.TXT`r")

    $writePrompt = Read-PicoUntil `
        -Pattern 'Enter text \(end with \. on its own line\):\s*' `
        -TimeoutSeconds 15

    Write-Host $writePrompt

    # The Pico CLI stores each input line with a trailing newline.
    $port.Write($AppId + "`r")
    $port.Write(".`r")

    $response = Read-PicoPrompt -TimeoutSeconds 120
    Write-Host $response

    if ($response -notmatch 'Wrote\s+\d+\s+bytes to STEAMID\.TXT') {
        throw 'Pico did not confirm writing STEAMID.TXT.'
    }
}

function Verify-SteamIdFile {
    param([string]$AppId)

    Write-Host 'Verifying STEAMID.TXT...' -ForegroundColor Yellow

    $response = Send-PicoCommand 'cat STEAMID.TXT' 30

    $escapedAppId = [regex]::Escape($AppId)
    if ($response -notmatch "(?m)^\s*$escapedAppId\s*$") {
        throw 'Verification failed: file contents do not match the entered AppID.'
    }

    Write-Host 'Verification successful.' -ForegroundColor Green
}

try {
    Write-Host ''
    Write-Host '========================================' -ForegroundColor DarkCyan
    Write-Host '       PICO FLOPPY GAME PREPARER' -ForegroundColor Cyan
    Write-Host '========================================' -ForegroundColor DarkCyan
    Write-Host ''

    do {
        $AppId = (Read-Host 'Enter Steam AppID').Trim()
        if ($AppId -notmatch '^[1-9][0-9]{0,9}$') {
            Write-Host 'AppID must be a positive number containing 1 to 10 digits.' -ForegroundColor Red
        }
    } while ($AppId -notmatch '^[1-9][0-9]{0,9}$')

    Write-Host ''
    Write-Host 'IMPORTANT: Formatting will erase the inserted floppy disk.' -ForegroundColor Red
    Write-Host "The following AppID will be written: $AppId"
    Write-Host "Insert the disk into the drive and close any serial terminal using $PortName."
    $answer = Read-Host 'Type FORMAT to continue'

    if ($answer -cne 'FORMAT') {
        Write-Host 'Cancelled. No disk changes were made.' -ForegroundColor Yellow
        $exitCode = 2
        throw 'USER_CANCELLED'
    }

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
    $port.WriteTimeout = 5000

    Write-Host "Opening $PortName..."
    try {
        $port.Open()
    }
    catch {
        $openError = $_.Exception.Message
        throw "Cannot open $PortName. Stop FloppyLauncher.ps1 and close any serial terminal using this port, then check the COM number in Device Manager. Details: $openError"
    }

    # Opening the CDC port may reset the Pico.
    Start-Sleep -Seconds 3

    # Keep the boot output in the receive buffer; consume its first CLI prompt.
    $boot = Read-PicoPrompt -TimeoutSeconds 30
    Write-Host $boot

    Write-Host 'Selecting floppy drive...'
    $selectResponse = Send-PicoCommand 'select on' 15
    $driveSelected = $true

    Start-Sleep -Milliseconds 500

    # Check write protection before attempting to format.
    $status = Send-PicoCommand 'status' 15

    if ($status -match 'Write protected:\s*YES') {
        throw 'The inserted floppy is write-protected. Unlock it and try again.'
    }

    if ($status -match 'Disk changed:\s*YES') {
        Write-Host 'Waiting for the drive to acknowledge the inserted disk...'
        $diskReady = $false

        for ($attempt = 0; $attempt -lt 10; $attempt++) {
            Start-Sleep -Milliseconds 500
            $status = Send-PicoCommand 'status' 15

            if ($status -match 'Write protected:\s*YES') {
                throw 'The inserted floppy is write-protected. Unlock it and try again.'
            }

            if ($status -match 'Disk changed:\s*no') {
                $diskReady = $true
                break
            }
        }

        if (-not $diskReady) {
            throw 'The drive still reports Disk changed: YES. Reinsert the disk and try again.'
        }
    }

    Invoke-PicoFormat
    Write-SteamIdFile -AppId $AppId
    Verify-SteamIdFile -AppId $AppId

    Write-Host ''
    Write-Host '========================================' -ForegroundColor Green
    Write-Host ' FLOPPY READY!' -ForegroundColor Green
    Write-Host " STEAMID.TXT contains: $AppId" -ForegroundColor Green
    Write-Host '========================================' -ForegroundColor Green
}
catch {
    if ($_.Exception.Message -ne 'USER_CANCELLED') {
        Write-Host ''
        Write-Host 'ERROR:' -ForegroundColor Red
        Write-Host $_.Exception.Message -ForegroundColor Red
        $exitCode = 1
    }
}
finally {
    if ($null -ne $port -and $port.IsOpen) {
        if ($driveSelected) {
            try {
                $port.DiscardInBuffer()
                $port.Write("unmount`r")
                [void](Read-PicoPrompt -TimeoutSeconds 15)
            }
            catch {
                # Continue to hardware cleanup even if unmount fails.
            }
        }

        try {
            $port.DiscardInBuffer()
            $port.Write("motor off`r")
            [void](Read-PicoPrompt -TimeoutSeconds 10)
        }
        catch {
            # Ignore cleanup communication errors.
        }

        try {
            $port.DiscardInBuffer()
            $port.Write("select off`r")
            [void](Read-PicoPrompt -TimeoutSeconds 10)
        }
        catch {
            # Ignore cleanup communication errors.
        }

        $port.Close()
    }
}

exit $exitCode
