###################################################
# Wrapper for Minecraft Bedrock Edition Server    
# 
#  1) Launch the server.
#  2) Prevent PC from sleeping.
#  3) Backup periodically (No shutdown necessary!)
#  4) Shut down server if no one online for xx min.
#  5) Automatic server updates.
# 
# And maybe later...
#  6) Warn before shutdown. 
#  7) Incremental backup scheme
#  8) Timestamp logs and maybe even write to logfile
# 
# And maybe never...
#  9) Use the TypeScript / node.js API instead. https://learn.microsoft.com/en-us/minecraft/creator/documents/scriptingservers
#
#
# Known Issues
# - If someone logs onto the server before initial backup completes, they don't get counted as a logged in user, which may mean the script thinks no one is logged in and shuts down the server after idle timeout is reached. 
#
# I recommend running this with a .bat file containing:
#  powershell.exe -ExecutionPolicy Bypass -NoExit -File "C:\Minecraft Server\MinecraftServerLaunchWrapper.ps1"
#
###################################################

### Configuration Variables
$serverLocation = 'D:\Minecraft Server' # Directory where bedrock_server.exe lives
$backupLocation = 'D:\Minecraft Server Backups' # Directory to store backup files - should not be inside $serverLocation (or vice versa)
$backupMinutes  = 10 # How frequently after starting to create automatic backups
$maxBackups     = 90 # Maximum number of backup archives before oldest one gets deleted
$idleShutdown   = 10 # After how many minutes of no one being logged in should we stop the server
$servercolor    = "Gray" # Just text color in the console, no biggie.
$scriptcolor    = "Green"


### Initialize Variables
$processObj  = New-Object System.Diagnostics.Process # 
$task        = $null # This will be used for asynchronous reading of the stdout stream.
$errortask   = $null # This will be used for asynchronous reading of the stderr stream.
$backupTimer = New-Object -TypeName System.Diagnostics.Stopwatch
$idleTimer   = New-Object -TypeName System.Diagnostics.Stopwatch
$onlineusers = 0 # Track how many people are logged in for purposes of idle shutdown timer.
$updateBackupJob = $null # Compresses an update rollback snapshot without delaying server launch.
$ErrorActionPreference = "Continue" # Should be default anyway, but just in case.
$Global:PendingUpdateBackup = $null # Set by Update-Server when a rollback snapshot is ready to compress.


### Setting Log Information 
if(!(Test-Path -path "$backupLocation\logs")){
    Write-Host "Didn't find the Log folder. Creating it now"
    $null = New-Item -Path "$backupLocation\logs" -ItemType Directory
}
$Now = get-date
$LogFile = "$backupLocation\logs\" + $Now.ToString("yyyy-MM-dd-HH-mm-ss") + "-minecraft-wrapper-script.log" # Defining Log name and path
Start-Transcript -Path $LogFile # Starting the LOG
$DebugPreference = 'SilentlyContinue'
$WarningPreference = 'Continue'
$VerbosePreference = 'SilentlyContinue'
$InformationPreference = 'SilentlyContinue'


### Get original sleep Setting# Run the powercfg query command and capture its output
$output = & powercfg /query SCHEME_CURRENT SUB_SLEEP STANDBYIDLE
# Parse the output to find the "Current AC Power Setting Index"
foreach ($line in $output) {
    if ($line -match "Current AC Power Setting Index:\s+0x([0-9a-fA-F]+)") {
        # Convert the hex value to a decimal number
        $currentACSettingSeconds = [convert]::ToInt32($matches[1], 16)
        break
    }
}
if ($null -ne $currentACSettingSeconds) {
    # Convert seconds to minutes
    $sleepSetting = [math]::Floor($currentACSettingSeconds / 60)
    Write-Output "Current AC sleep timeout: $sleepSetting minutes."
} else {
    Write-Output "Unable to find the current AC sleep timeout setting."
}


### Main
function MAIN {
    
    # Update Server Version First
    $updateStatus = Update-Server

    # Launch Server
    $pinfo = New-Object System.Diagnostics.ProcessStartInfo
        $pinfo.FileName = "$serverLocation\bedrock_server.exe"
        $pinfo.RedirectStandardError = $true
        $pinfo.RedirectStandardOutput = $true
        $pinfo.RedirectStandardInput = $true
        $pinfo.UseShellExecute = $false
    $processObj.StartInfo = $pinfo
    $processObj.Start() | Out-Null

    # Wait until fully running
    for () {
        $line = $processObj.StandardOutput.ReadLine() # Not using Async here because I want to block until the server is really running. Doing this runs the risk of hanging my script if it doesn't launch properly.
        Write-Host $line -ForegroundColor $servercolor
        if ($line -match "Server started.") {
            break
        }
    }
    $idleTimer.Start()
    Write-Host "LaunchWrapper identified server successful launch." -ForegroundColor $scriptcolor

    # Add a helper message for server info
    $ip = (Get-NetIPAddress | Where-Object {$_.SuffixOrigin -eq "Dhcp" -and $_.AddressFamily -eq "IPv4"}).IPAddress
    $temp = Select-String -path "$serverLocation\server.properties" -Pattern "server-name=(.+)" -AllMatches
    $serverName = $temp.Matches.Groups[1].value
    $temp = Select-String -path "$serverLocation\server.properties" -Pattern "server-port=([0-9]+)" -AllMatches
    $port = $temp.Matches.Groups[1].value
    Write-Host "Server Name: $serverName" -ForegroundColor $scriptcolor
    Write-Host "Server IP:   $ip" -ForegroundColor $scriptcolor
    Write-Host "Server Port: $port" -ForegroundColor $scriptcolor

    # This is how we can send and receive commands to the server
    $streamWriter = $processObj.StandardInput
    # Then use $streamWriter.WriteLine("text here")
    $task = $processObj.StandardOutput.ReadLineAsync() # Begins listening, will check for content later
    $errortask = $processObj.StandardError.ReadLineAsync() # Same.

    # Compress the update rollback snapshot now that the server is available.
    if ($Global:PendingUpdateBackup) {
        $updateBackupJob = Start-UpdateBackupCompression -SourcePath $Global:PendingUpdateBackup
        $Global:PendingUpdateBackup = $null
    }

    # Prevent sleep
    & Powercfg /Change standby-timeout-ac 0

    # Start the timer now. The first world backup occurs after the normal interval so
    # startup and player tracking are not blocked by copying and compression.
    $backupTimer.Start()
    
    # Process monitoring loop
    while ($processObj.HasExited -eq $false) { # Apparently .Responding is not reliable.
        
        # Look for user input
        if ([Console]::KeyAvailable) {
            $key = [Console]::ReadKey($true)
            $key = $key.Key
            if ($key -eq "F12") {
                Write-Host "Enter a command to send the server: " -NoNewline -ForegroundColor $scriptcolor
                $command = Read-Host
                $streamWriter.WriteLine($command)
            }
            else {
                Write-Host "You hit the key $key. If you want to send the server commands, press F12 first." -ForegroundColor $servercolor
            }
        }


        # Process anything incomming from the server.
        Start-Sleep -Milliseconds 2
        while ($task.IsCompleted) {
            Write-Host $task.Result -ForegroundColor $servercolor
        
            # Is it a log in?
            if ($task.Result -match "Player connected") {
                $onlineusers += 1
                $idleTimer.Reset()
                Write-Host "Logged in users: $onlineusers" -ForegroundColor $scriptcolor
            }

            # Is it a log out?
            elseif ($task.Result -match "Player disconnected") {
                $onlineusers -= 1
                if ($onlineusers -le 0) {
                    $idleTimer.Start()
                    Write-Host "Logged in users: $onlineusers" -ForegroundColor $scriptcolor
                }
            }
            
            $task = $processObj.StandardOutput.ReadLineAsync()
            Start-Sleep -Milliseconds 2
        }


        # If time for a periodic backup
        if ($backupTimer.Elapsed.Minutes -ge $backupMinutes) {
            $task = Create-Backup
            $backupTimer.Restart()        
        }


        # Idle check
        if ($idleTimer.Elapsed.Minutes -eq ($idleShutdown -1)) {
            Write-Host "No one has been logged in for $($idleTimer.Elapsed.Minutes) minutes. Shutting down in 1 minute!" -ForegroundColor $scriptcolor
        }
        if ($idleTimer.Elapsed.Minutes -ge $idleShutdown) {
            Write-Host "No one has been logged in for $($idleTimer.Elapsed.Minutes) minutes. Stopping the server." -ForegroundColor $scriptcolor
            $streamWriter.WriteLine("stop")
        }


        # Dump stderr
        while ($errortask.IsCompleted) {
            Write-Host $errortask.Result -ForegroundColor Red
            $errortask = $processObj.StandardError.ReadLineAsync()
            Start-Sleep -Milliseconds 2
        }


        # Report completion of update backup compression without blocking server monitoring.
        if ($updateBackupJob -and $updateBackupJob.State -in @("Completed", "Failed", "Stopped")) {
            $compressionResult = Receive-Job -Job $updateBackupJob
            if ($updateBackupJob.State -eq "Completed" -and $compressionResult.Success) {
                Write-Host $compressionResult.Message -ForegroundColor $scriptcolor
            } else {
                Write-Host "Update backup compression failed. The uncompressed rollback snapshot was retained." -ForegroundColor Red
                if ($compressionResult.Message) {
                    Write-Host $compressionResult.Message -ForegroundColor Red
                }
            }
            Remove-Job -Job $updateBackupJob
            $updateBackupJob = $null
        }

        # Reduce burden of this loop
        Start-Sleep -Seconds 1
    }

    # Process no longer running
    Write-Host "Server has exited." -ForegroundColor $scriptcolor
    & Powercfg /Change standby-timeout-ac $sleepSetting
    Write-Host "Computer sleep setting reset to $sleepSetting minutes." -ForegroundColor $scriptColor
    Stop-Transcript

}


### Common Functions

function Create-Backup {
    Write-Host "Time for a backup..." -ForegroundColor $scriptcolor

    try {
        # We need the server to be prepared to take a backup. Send command and await confirmation.
        $held = 0
        $streamWriter.WriteLine("save hold")
        while ($held -eq 0) { # Wait to get confirmation of "Saving..."
            while ($task.IsCompleted -eq $false) { Start-Sleep -Milliseconds 1 }
            Write-Host $task.Result -ForegroundColor $servercolor
            if ($task.Result -match 'Saving') { 
                $held = 1
            }
            $task = $processObj.StandardOutput.ReadLineAsync()
        }
        
        # Now we need the list of files to backup. Similarly, send command and await confirmation.
        Start-Sleep -Milliseconds 50 # Because I was getting a "A previous save has not been completed." error. 
        $returnstring = ""
        $streamWriter.WriteLine("save query")
        while ($returnstring -eq "") {
            while ($task.IsCompleted -eq $false) { Start-Sleep -Milliseconds 1 }
            Write-Host $task.Result -ForegroundColor $servercolor
            if ($task.Result -match 'Data saved') {
                # The next line should be what we want. 
                $task = $processObj.StandardOutput.ReadLineAsync()
                while (-not $task.IsCompleted) { Start-Sleep -Milliseconds 1 }
                Write-Host $task.Result -ForegroundColor $servercolor
                $returnstring = $task.Result
            }
            elseif ($task.Result -match 'save has not') { # Because I was getting a "A previous save has not been completed." error.
                Start-Sleep -Seconds 1
                $streamWriter.WriteLine("save query")
            }
            $task = $processObj.StandardOutput.ReadLineAsync() 
        }
        
        # Process the list of files to backup.
        $timestamp = Get-Date -Format "yyyy-MM-dd_HH_mm"
        $null = mkdir $backupLocation\$timestamp
        foreach ($line in $returnstring -split ', ') {
            $file = ""
            $file = ($line -split ':')[0] -replace '/', '\'
            $filepath = $serverLocation+"\worlds\"+$file
            $null = New-Item -ItemType File -Path "$backupLocation\$timestamp\$file" -Force # Touch to force subdirectory creation
            $null = Copy-Item -Path $filepath -Destination $backupLocation\$timestamp\$file
        }
        
        # Set the server back to normal mode.
        $streamWriter.WriteLine("save resume")
        while ($held -eq 1) { # Wait to get confirmation of "Changes to the world are resumed."
            while ($task.IsCompleted -eq $false) { Start-Sleep -Milliseconds 1 }
            Write-Host $task.Result -ForegroundColor $servercolor
            if ($task.Result -match 'are resumed') { 
                $held = 0
            }
            $task = $processObj.StandardOutput.ReadLineAsync()           
        }

        # Compress and clean up
        Compress-Zip -SourcePath "$backupLocation\$timestamp" -ZipPath ($backupLocation + "\" + $timestamp + ".zip")
        Remove-Item -LiteralPath "$backupLocation\$timestamp" -Force -Recurse
        $items = Get-ChildItem $backupLocation
        if ($items.Count -gt $maxBackups) {
            $items | Sort-Object LastWriteTime -Descending | Select-Object -Last 1 | Remove-Item
        }
        
        Write-Host "Backup completed." -ForegroundColor $scriptcolor
    }
    catch {
        Write-Host "Backup had an issue!! Continuing anyway." -ForegroundColor Red
    }
    return $task # Because of scope issues I assume. This was causing a persistent error before capturing and returning this. 
}



# Server version update
function Update-Server {
    <#
        .SYNOPSIS
            Script for automating Minecraft Bedrock Server Updating for Windows
            Adapted from https://github.com/XingLii/minecraft-bedrock-windows-updater-powershell-script/blob/main/Update_Bedrock_Server.ps1
        .DESCRIPTION
            Script which will automatically retrieve the newest version of Bedrock Minecraft.
            Then download it and install the newest version. 
    #>


    #Setup Folders
    if(!(Test-Path -path "$backupLocation/Downloads")){
        Write-Host "Didn't find the Download folder. Creating it now" -ForegroundColor $scriptColor
        $null = New-Item -Path "$backupLocation/Downloads" -ItemType Directory
    }

    #Create First Time Version File
    if(!(Test-Path "$backupLocation/version.txt")){
        Write-Host "Didn't find the Version File. Creating it now" -ForegroundColor $scriptColor
        $null = New-Item "$backupLocation/version.txt" -ItemType File -Force
    }

    # Currrent version is based on last time this script downloaded a new one.
    $local_version = Get-Content -Path "$backupLocation/version.txt"
    Write-Host "Current version found: $($local_version)" -ForegroundColor $scriptColor

    # Online update available?
    Write-Host "Checking for available version online" -ForegroundColor $scriptColor
    try {
        # Get latest stable version info from Bedrock-OSS
        $versions = Invoke-RestMethod -Uri "https://raw.githubusercontent.com/Bedrock-OSS/BDS-Versions/main/versions.json"
        $online_version = $versions.windows.stable

        Write-Host "Online version found: $($online_version)" -ForegroundColor $scriptColor
    }
    catch {
        Write-Host "Unable to get online version. Abandoning update attempt." -ForegroundColor Red
        return "Error"
    }

    # If already up to date.
    if ($local_version -eq $online_version) {
        Write-Host "Local version and Online version are identical." -ForegroundColor $scriptColor
        return "Already current."
    }


    # Else, local version is different and we need to update the server
    else {
        Write-Host "There are different Online and Local versions." -ForegroundColor $scriptColor

        try {
            # Download the new version of Minecraft.
            $info = Invoke-RestMethod -Uri "https://raw.githubusercontent.com/Bedrock-OSS/BDS-Versions/main/windows/$online_version.json"
            $download_link = $info.download_url
            $localZipName = "bedrock-server-$online_version.zip"
            $localZip = "$backupLocation\Downloads\$localZipName"

            try {
                $response = Invoke-WebRequest -Uri $download_link -Method Head -UseBasicParsing
                $expectedSize = [int64]$response.Headers["Content-Length"]
            } catch {
                Write-Warning "Failed to get expected file size from the server. Assuming 30 MB."
                $expectedSize = 31457280
            }

            # Check if the correct ZIP already exists
            if ((Test-Path $localZip -PathType Leaf) -and ((Get-Item $localZip).Length -eq $expectedSize)) {
                Write-Host "Found existing ZIP for version $online_version with correct size. Skipping download." -ForegroundColor $scriptColor
            } else {
                Write-Host "Downloading the new version of the server from $download_link. Expected size: $expectedSize." -ForegroundColor $scriptColor
                try {
                    Invoke-WebRequest -Uri $download_link -OutFile "$localZip" -UseBasicParsing
                    $actualSize = (Get-Item "$localZip").Length
                    if ($actualSize -eq $expectedSize) {
                        Write-Host "Download completed successfully and file size matches." -ForegroundColor $scriptColor
                    } else {
                        throw "Downloaded file size ($actualSize) does not match expected size ($expectedSize)."
                    }
                } catch {
                    Write-Warning "Automatic download failed: $_"
                    Write-Host "Please manually download the server from:"
                    Write-Host $download_link
                    Write-Host "Save it as $localZip"
                    do {
                        $null = Read-Host "Press Enter after you have downloaded and placed the file in the correct location"
                    } until (Test-Path $localZip)
                    Write-Host "File detected. Continuing with the update."
                }
            }

            # Extract to a staging folder first so a bad archive cannot partially
            # overwrite the live installation before it has been validated.
            $stagingPath = "$backupLocation\Downloads\staging-$online_version"
            if (Test-Path $stagingPath) {
                Remove-Item -LiteralPath $stagingPath -Recurse -Force
            }
            $null = New-Item -Path $stagingPath -ItemType Directory
            Expand-Zip-Overwrite -ZipPath $localZip -DestPath $stagingPath

            if (!(Test-Path "$stagingPath\bedrock_server.exe" -PathType Leaf)) {
                throw "The staged update does not contain bedrock_server.exe. The live server was not changed."
            }

            # Stop an existing server only after the update is staged and validated.
            if ($Null -ne (get-process "bedrock_server.exe" -ea SilentlyContinue)) {
                Write-Warning -Message "Looks like an instance of the server is already running! Stopping the Minecraft service..."
                Get-Process | ? {$_.ProcessName -eq "bedrock_server.exe"} | Stop-Process -Force
                start-sleep -s 2
            }

            # Create a minimal rollback snapshot. Only configuration and files that
            # the staged update will replace are copied; worlds have separate backups.
            Write-Host "Creating rollback snapshot of files replaced by the update" -ForegroundColor $scriptColor
            $versionBackupRoot = "$backupLocation\ServerVersionBackup"
            if(!(Test-Path -path $versionBackupRoot)){
                Write-Host "Didn't find the backup folder. Creating it now" -ForegroundColor $scriptColor
                $null = New-Item -Path $versionBackupRoot -ItemType Directory
            }
            $backupTimestamp = Get-Date -Format "yyyy-MM-dd_HH-mm-ss"
            $backup_folder = "$versionBackupRoot\bedrock-server-$($local_version)-$backupTimestamp"
            $null = New-Item -Path $backup_folder -ItemType Directory

            $configurationFiles = @("permissions.json", "server.properties", "allowlist.json")
            foreach ($configurationFile in $configurationFiles) {
                $currentPath = Join-Path $serverLocation $configurationFile
                if (Test-Path $currentPath -PathType Leaf) {
                    Copy-Item -LiteralPath $currentPath -Destination (Join-Path $backup_folder $configurationFile) -Force -ErrorAction Stop
                }
            }

            $stagedFiles = Get-ChildItem -LiteralPath $stagingPath -File -Recurse -Force
            foreach ($stagedFile in $stagedFiles) {
                $relativePath = $stagedFile.FullName.Substring($stagingPath.Length).TrimStart('\')
                $currentPath = Join-Path $serverLocation $relativePath
                $backupPath = Join-Path $backup_folder $relativePath
                if ((Test-Path $currentPath -PathType Leaf) -and !(Test-Path $backupPath -PathType Leaf)) {
                    $backupParent = Split-Path -Parent $backupPath
                    if (!(Test-Path $backupParent)) {
                        $null = New-Item -Path $backupParent -ItemType Directory -Force
                    }
                    Copy-Item -LiteralPath $currentPath -Destination $backupPath -Force -ErrorAction Stop
                }
            }

            # Install the validated staged files over the current server.
            Write-Host "Installing the validated server update" -ForegroundColor $scriptColor
            Get-ChildItem -LiteralPath $stagingPath -Force | ForEach-Object {
                Copy-Item -LiteralPath $_.FullName -Destination $serverLocation -Recurse -Force -ErrorAction Stop
            }

            # Copying old Configurations files to the new server
            Write-Host "Copying permissions file into new server" -ForegroundColor $scriptColor
            if (Test-Path "$backup_folder\permissions.json") {
                Copy-Item "$backup_folder\permissions.json" -Destination $serverLocation -Force -ErrorAction Stop
            }
            Write-Host "Copying server properties file into new server" -ForegroundColor $scriptColor
            if (Test-Path "$backup_folder\server.properties") {
                Copy-Item "$backup_folder\server.properties" -Destination $serverLocation -Force -ErrorAction Stop
            }
            Write-Host "Copying allowlist file into new server" -ForegroundColor $scriptColor
            if (Test-Path "$backup_folder\allowlist.json") {
                Copy-Item "$backup_folder\allowlist.json" -Destination $serverLocation -Force -ErrorAction Stop
            }


            # Creating new Version text file
            Write-Host "Creating a new version.txt file" -ForegroundColor $scriptColor
            $version_file = "$backupLocation\version.txt"
            $null = New-Item $version_file -ItemType File -Force
            Add-Content -Path $version_file -Value "$($online_version)" -NoNewline

            # Defer compression until after the server has launched. The uncompressed
            # snapshot remains usable if launch or background compression fails.
            $Global:PendingUpdateBackup = $backup_folder

            # Staging is no longer needed after a successful install.
            Remove-Item -LiteralPath $stagingPath -Recurse -Force


            # Cleaning up downloaded files
            Write-Host "Remove temp download files" -ForegroundColor $scriptColor
            if(Test-Path "$serverLocation\Downloads\bedrock-server.zip"){
                Remove-Item -Path "$serverLocation\Downloads\bedrock-server.zip" -Force
            }


            # All done
            Write-Host "Server update complete." -ForegroundColor $scriptColor
            return "Updated to $online_version"
        }
        
        catch {
            Write-Warning -Message "Attempt to update had an error."
            Write-Host $error -ForegroundColor Red
            return "Error"
        }
    }

    return "Shouldn't get here."
}


# --- ZIP Utility Selection and Efficiency ---

# Global variable to store the best zip method
$Global:ZipMethod = $null

function Use-ZipMethod {
    param (
        [ValidateSet("ExpandArchive", "DotNet", "SevenZipLocal", "SevenZipPath")]
        [string]$Method
    )
    $Global:ZipMethod = $Method
}

function Detect-ZipMethod {
    # Try 7za.exe in script folder
    if ($PSScriptRoot) {
        $scriptDir = $PSScriptRoot
    } elseif ($MyInvocation.PSScriptRoot) {
        $scriptDir = $MyInvocation.PSScriptRoot
    } else {
        $scriptDir = Split-Path -Parent $PSCommandPath
    }
    $sevenZipLocal = Join-Path $scriptDir "7za.exe"
    if (Test-Path $sevenZipLocal) {
        Use-ZipMethod "SevenZipLocal"
        return $sevenZipLocal
    }

    # Try 7z/7za in PATH
    $sevenZipCmd = Get-Command 7z.exe -ErrorAction SilentlyContinue
    if (-not $sevenZipCmd) { $sevenZipCmd = Get-Command 7za.exe -ErrorAction SilentlyContinue }
    if ($sevenZipCmd) {
        Use-ZipMethod "SevenZipPath"
        return $sevenZipCmd.Source
    }

    # Try .NET ZipFile
    try {
        Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction Stop
        $null = [IO.Compression.ZipFile]
        Use-ZipMethod "DotNet"
        return $null
    } catch {}

    # Fallback to Expand-Archive
    Use-ZipMethod "ExpandArchive"
    return $null
}

function Expand-Zip-Overwrite {
    param (
        [string]$ZipPath,
        [string]$DestPath
    )
    if (-not $Global:ZipMethod) { $Global:SevenZipPath = Detect-ZipMethod }
    switch ($Global:ZipMethod) {
        "SevenZipLocal" {
            & $Global:SevenZipPath x -y -o"$DestPath" "$ZipPath"
        }

        "SevenZipPath" {
            & $Global:SevenZipPath x -y -o"$DestPath" "$ZipPath"
        }

        "DotNet" {
            $zip = [System.IO.Compression.ZipFile]::OpenRead($ZipPath)
            foreach ($entry in $zip.Entries) {
                $target = Join-Path $DestPath $entry.FullName
                if ($entry.Name) {
                    $dir = Split-Path $target
                    if (!(Test-Path $dir)) { New-Item -ItemType Directory -Path $dir | Out-Null }
                    $entry.ExtractToFile($target, $true) # $true = overwrite
                } else {
                    if (!(Test-Path $target)) { New-Item -ItemType Directory -Path $target | Out-Null }
                }
            }
            $zip.Dispose()
        }

        "ExpandArchive" {
            Expand-Archive -Path $ZipPath -DestinationPath $DestPath -Force
        }
    }
}

function Compress-Zip {
    param (
        [string]$SourcePath,
        [string]$ZipPath
    )
    if (-not $Global:ZipMethod) { $Global:SevenZipPath = Detect-ZipMethod }
    switch ($Global:ZipMethod) {
        "SevenZipLocal" {
            & $Global:SevenZipPath a -tzip "$ZipPath" "$SourcePath\*" | Out-Null
        }
        "SevenZipPath" {
            & $Global:SevenZipPath a -tzip "$ZipPath" "$SourcePath\*" | Out-Null
        }
        "DotNet" {
            [IO.Compression.ZipFile]::CreateFromDirectory($SourcePath, $ZipPath, 'Fastest', $false)
        }
        "ExpandArchive" {
            Compress-Archive -Path "$SourcePath\*" -DestinationPath $ZipPath -Force
        }
    }
}


function Start-UpdateBackupCompression {
    param (
        [string]$SourcePath
    )

    if (-not $Global:ZipMethod) { $Global:SevenZipPath = Detect-ZipMethod }
    $zipPath = "$SourcePath.zip"
    $zipMethod = $Global:ZipMethod
    $sevenZipPath = $Global:SevenZipPath

    Write-Host "Compressing the update rollback snapshot in the background" -ForegroundColor $scriptColor
    return Start-Job -ScriptBlock {
        param ($SourcePath, $ZipPath, $ZipMethod, $SevenZipPath)

        try {
            switch ($ZipMethod) {
                "SevenZipLocal" {
                    & $SevenZipPath a -tzip "$ZipPath" "$SourcePath\*" | Out-Null
                    if ($LASTEXITCODE -ne 0) { throw "7-Zip exited with code $LASTEXITCODE." }
                }
                "SevenZipPath" {
                    & $SevenZipPath a -tzip "$ZipPath" "$SourcePath\*" | Out-Null
                    if ($LASTEXITCODE -ne 0) { throw "7-Zip exited with code $LASTEXITCODE." }
                }
                "DotNet" {
                    Add-Type -AssemblyName System.IO.Compression.FileSystem
                    [IO.Compression.ZipFile]::CreateFromDirectory($SourcePath, $ZipPath, 'Fastest', $false)
                }
                "ExpandArchive" {
                    Compress-Archive -Path "$SourcePath\*" -DestinationPath $ZipPath -Force
                }
                default {
                    throw "No supported ZIP method was selected."
                }
            }

            if (!(Test-Path $ZipPath -PathType Leaf)) {
                throw "The rollback archive was not created."
            }

            Remove-Item -LiteralPath $SourcePath -Recurse -Force
            [PSCustomObject]@{
                Success = $true
                Message = "Update rollback snapshot compressed successfully."
            }
        }
        catch {
            if (Test-Path $ZipPath -PathType Leaf) {
                Remove-Item -LiteralPath $ZipPath -Force
            }
            [PSCustomObject]@{
                Success = $false
                Message = $_.Exception.Message
            }
        }
    } -ArgumentList $SourcePath, $zipPath, $zipMethod, $sevenZipPath
}

# --- END ZIP Utility Functionality ---

MAIN
