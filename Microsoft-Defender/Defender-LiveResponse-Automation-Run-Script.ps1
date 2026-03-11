#=== Configuration ===
# Here the necessary variables are defined, such as authentication credentials
$tenantId = "your-tenant-id"
$clientId = "your-client-id"
$clientSecret = "your-client-secret"

# File details
$fileName = "Your-Script-Name.ps1"
$scriptPath = "C:\path\$fileName" # Adjust this path to where your file is located
$csvPath = "C:\path\Devices.csv" # Path to CSV file with DeviceID and DeviceName columns
$maxRetries = 3  # Maximum number of attempts for errors
$maxParallelDevices = 10  # Maximum number of devices processed simultaneously

# === Helper Functions ===
# Function to get error response details (compatible with all PowerShell versions)
function Get-ErrorResponseDetails {
    param (
        [Parameter(Mandatory=$true)]
        [object]$ErrorObject
    )

    try {
        if ($null -eq $ErrorObject.Exception.Response) {
            return "No response details available: $($ErrorObject.Exception.Message)"
        }

        # PowerShell Core / PS 7+ method
        if ($PSVersionTable.PSVersion.Major -ge 6) {
            $responseBody = $ErrorObject.ErrorDetails.Message
            if ([string]::IsNullOrEmpty($responseBody)) {
                $responseBody = $ErrorObject.Exception.Response.Content.ReadAsStringAsync().Result
            }
            return $responseBody
        }
        # Windows PowerShell 5.1 method
        else {
            $responseStream = $ErrorObject.Exception.Response.GetResponseStream()
            $reader = New-Object System.IO.StreamReader($responseStream)
            $responseBody = $reader.ReadToEnd()
            $reader.Dispose()
            return $responseBody
        }
    }
    catch {
        return "Could not read response details: $($_.Exception.Message)"
    }
}

# Function to extract action ID from error message
function Extract-ActionIdFromError {
    param (
        [Parameter(Mandatory=$true)]
        [string]$ErrorMessage
    )

    try {
        if ($ErrorMessage -match "active action id: ([0-9a-fA-F-]+)") {
            return $matches[1]
        }
        return $null
    }
    catch {
        return $null
    }
}

# Function to get new token
function Get-NewToken {
    param(
        [string]$TenantId,
        [string]$ClientId,
        [string]$ClientSecret
    )
    try {
        $authUrl = "https://login.microsoftonline.com/$TenantId/oauth2/v2.0/token"
        $authBody = @{
            client_id = $ClientId
            scope = "https://api.securitycenter.microsoft.com/.default"
            client_secret = $ClientSecret
            grant_type = "client_credentials"
        }
        $tokenResponse = Invoke-RestMethod -Uri $authUrl -Method Post -Body $authBody
        return $tokenResponse.access_token
    }
    catch {
        return $null
    }
}

# === Authentication ===
Write-Host "Performing authentication..."
$token = Get-NewToken -TenantId $tenantId -ClientId $clientId -ClientSecret $clientSecret
if ($null -eq $token) {
    Write-Host "Authentication failed. Script aborted." -ForegroundColor Red
    exit
}

# === Upload file to library (one-time) ===
Write-Host "Uploading script to library..."

try {
    $libraryUploadUrl = "https://api.securitycenter.microsoft.com/api/libraryfiles"

    $fileContent = Get-Content -Path $scriptPath -Raw
    if (-not $fileContent) {
        $fileContent = " "
    }

    $boundary = [System.Guid]::NewGuid().ToString()
    $contentType = "multipart/form-data; boundary=$boundary"

    $bodyLines = @(
        "--$boundary",
        "Content-Disposition: form-data; name=`"file`"; filename=`"$fileName`"",
        "Content-Type: application/octet-stream",
        "",
        $fileContent,
        "--$boundary",
        "Content-Disposition: form-data; name=`"Description`"",
        "",
        "Script for Live Response",
        "--$boundary",
        "Content-Disposition: form-data; name=`"OverrideIfExists`"",
        "",
        "true",
        "--$boundary",
        "Content-Disposition: form-data; name=`"ParametersDescription`"",
        "",
        "",
        "--$boundary--"
    )

    $body = $bodyLines -join "`r`n"

    $uploadHeaders = @{
        "Authorization" = "Bearer $token"
        "Content-Type" = $contentType
    }

    $response = Invoke-RestMethod -Uri $libraryUploadUrl -Method Post -Headers $uploadHeaders -Body $body
    Write-Host "File uploaded to library successfully. File ID: $($response.id)"
}
catch {
    $errorDetails = Get-ErrorResponseDetails -ErrorObject $_
    Write-Host "Error uploading file to library: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host "Response: $errorDetails" -ForegroundColor Red
    exit
}

# === Read CSV file with DeviceIDs and DeviceNames ===
try {
    $devices = Import-Csv -Path $csvPath
    if (-not $devices) {
        Write-Host "No devices found in CSV file." -ForegroundColor Yellow
        exit
    }

    $firstRecord = $devices[0]
    if (-not ($firstRecord.PSObject.Properties.Name -contains "DeviceID")) {
        Write-Host "Error: CSV file must contain a 'DeviceID' column." -ForegroundColor Red
        exit
    }

    $hasDeviceName = $firstRecord.PSObject.Properties.Name -contains "DeviceName"
    if (-not $hasDeviceName) {
        Write-Host "Warning: CSV file does not contain a 'DeviceName' column. Proceeding with DeviceID only." -ForegroundColor Yellow
    }

    Write-Host "Loaded $($devices.Count) devices from CSV."
}
catch {
    Write-Host "Error reading CSV file: $($_.Exception.Message)" -ForegroundColor Red
    exit
}

# === Process devices in parallel using Runspace Pool ===
Write-Host "`nStarting parallel processing with up to $maxParallelDevices concurrent devices..." -ForegroundColor Cyan

# Thread-safe result collection
$resultBag = [System.Collections.Concurrent.ConcurrentBag[object]]::new()

# Scriptblock executed in each runspace
$workerScript = {
    param(
        [string]$DeviceId,
        [string]$DeviceName,
        [string]$FileName,
        [string]$TenantId,
        [string]$ClientId,
        [string]$ClientSecret,
        [int]$MaxRetries
    )

    function Get-Token {
        param([string]$TenantId, [string]$ClientId, [string]$ClientSecret)
        try {
            $authUrl = "https://login.microsoftonline.com/$TenantId/oauth2/v2.0/token"
            $authBody = @{
                client_id     = $ClientId
                scope         = "https://api.securitycenter.microsoft.com/.default"
                client_secret = $ClientSecret
                grant_type    = "client_credentials"
            }
            $r = Invoke-RestMethod -Uri $authUrl -Method Post -Body $authBody
            return $r.access_token
        } catch { return $null }
    }

    function Get-ErrorBody {
        param([object]$Err)
        try {
            if ($null -eq $Err.Exception.Response) { return $Err.Exception.Message }
            if ($PSVersionTable.PSVersion.Major -ge 6) {
                $b = $Err.ErrorDetails.Message
                if ([string]::IsNullOrEmpty($b)) { $b = $Err.Exception.Response.Content.ReadAsStringAsync().Result }
                return $b
            } else {
                $s = $Err.Exception.Response.GetResponseStream()
                $rd = New-Object System.IO.StreamReader($s)
                $b = $rd.ReadToEnd(); $rd.Dispose(); return $b
            }
        } catch { return $Err.Exception.Message }
    }

    $log = [System.Collections.Generic.List[string]]::new()
    $log.Add("[$DeviceName] Starting...")

    # Get token and check device health
    $tok = Get-Token -TenantId $TenantId -ClientId $ClientId -ClientSecret $ClientSecret
    if ($null -eq $tok) {
        $log.Add("[$DeviceName] Authentication failed.")
        return [PSCustomObject]@{ DeviceID=$DeviceId; DeviceName=$DeviceName; Status="Error"; ResponseID=""; Error="Authentication error"; Log=$log }
    }
    $hdrs = @{ "Authorization" = "Bearer $tok"; "Content-Type" = "application/json" }

    try {
        $deviceInfo = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machines/$DeviceId" -Method Get -Headers $hdrs
        if ($deviceInfo.healthStatus -ne "Active") {
            $log.Add("[$DeviceName] Device not active (status: $($deviceInfo.healthStatus)). Skipping.")
            return [PSCustomObject]@{ DeviceID=$DeviceId; DeviceName=$DeviceName; Status="Inactive"; ResponseID=""; Error="Device not active"; Log=$log }
        }
        $log.Add("[$DeviceName] Device is active.")
    } catch {
        $errBody = Get-ErrorBody -Err $_
        $log.Add("[$DeviceName] Error checking device health: $errBody")
        return [PSCustomObject]@{ DeviceID=$DeviceId; DeviceName=$DeviceName; Status="Error"; ResponseID=""; Error="Health check failed: $($_.Exception.Message)"; Log=$log }
    }

    # Execute script with retry
    $success = $false
    $retryCount = 0
    $errorMsg = ""
    $responseId = ""

    while (-not $success -and $retryCount -lt $MaxRetries) {
        $retryCount++
        $log.Add("[$DeviceName] Attempt $retryCount...")

        try {
            $sessionBody = @{
                Commands = @(
                    @{ type = "RunScript"; params = @(@{ key = "ScriptName"; value = $FileName }) }
                )
                Comment = "Automated live response (attempt $retryCount)"
            } | ConvertTo-Json -Depth 10

            $resp = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machines/$DeviceId/runliveresponse" `
                -Method Post -Headers $hdrs -Body $sessionBody
            $responseId = $resp.id
            $log.Add("[$DeviceName] SUCCESS. Response ID: $responseId")
            $success = $true
        } catch {
            $errBody = Get-ErrorBody -Err $_
            $errorMsg = $_.Exception.Message
            $log.Add("[$DeviceName] Error (attempt $retryCount): $errorMsg | $errBody")

            if ($errBody -match "ActiveRequestAlreadyExists") {
                $log.Add("[$DeviceName] Active session detected. Attempting to cancel...")
                $activeId = $null
                if ($errBody -match "active action id: ([0-9a-fA-F-]+)") { $activeId = $matches[1] }

                if ($null -ne $activeId) {
                    try {
                        $cancelBody = @{ Comment = "Cancelled by automated script" } | ConvertTo-Json
                        Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions/$activeId/cancel" `
                            -Method Post -Headers $hdrs -Body $cancelBody | Out-Null
                        $log.Add("[$DeviceName] Session $activeId cancelled. Waiting 45s...")
                        Start-Sleep -Seconds 45
                    } catch {
                        $log.Add("[$DeviceName] Could not cancel session: $($_.Exception.Message)")
                        Start-Sleep -Seconds 60
                    }
                } else {
                    $log.Add("[$DeviceName] Could not extract action ID. Waiting 60s...")
                    Start-Sleep -Seconds 60
                }
            } else {
                $waitTime = 15 * $retryCount
                $log.Add("[$DeviceName] Waiting ${waitTime}s before retry...")
                Start-Sleep -Seconds $waitTime
            }

            if ($retryCount -lt $MaxRetries) {
                $tok = Get-Token -TenantId $TenantId -ClientId $ClientId -ClientSecret $ClientSecret
                $hdrs = @{ "Authorization" = "Bearer $tok"; "Content-Type" = "application/json" }
            }
        }
    }

    if ($success) {
        return [PSCustomObject]@{ DeviceID=$DeviceId; DeviceName=$DeviceName; Status="Success"; ResponseID=$responseId; Error=""; Log=$log }
    } else {
        return [PSCustomObject]@{ DeviceID=$DeviceId; DeviceName=$DeviceName; Status="Error"; ResponseID=""; Error="Failed after $MaxRetries attempts: $errorMsg"; Log=$log }
    }
}

# Build runspace pool
$pool = [RunspaceFactory]::CreateRunspacePool(1, $maxParallelDevices)
$pool.Open()

$jobs = [System.Collections.Generic.List[hashtable]]::new()

foreach ($device in $devices) {
    $deviceId   = $device.DeviceID
    $deviceName = if ($hasDeviceName) { $device.DeviceName } else { "Unknown" }

    if (-not $deviceId) {
        Write-Host "Warning: Device without DeviceID skipped." -ForegroundColor Yellow
        continue
    }

    $ps = [PowerShell]::Create()
    $ps.RunspacePool = $pool
    [void]$ps.AddScript($workerScript)
    [void]$ps.AddParameters(@{
        DeviceId    = $deviceId
        DeviceName  = $deviceName
        FileName    = $fileName
        TenantId    = $tenantId
        ClientId    = $clientId
        ClientSecret = $clientSecret
        MaxRetries  = $maxRetries
    })

    $jobs.Add(@{ PowerShell = $ps; Handle = $ps.BeginInvoke(); DeviceId = $deviceId; DeviceName = $deviceName })
    Write-Host "Queued: $deviceId ($deviceName)" -ForegroundColor DarkCyan
}

Write-Host "`nWaiting for $($jobs.Count) jobs to complete..." -ForegroundColor Cyan

# Collect results
$results = @()
foreach ($job in $jobs) {
    try {
        $result = $job.PowerShell.EndInvoke($job.Handle)
        if ($result) {
            $obj = $result[0]
            # Print per-device log lines
            foreach ($line in $obj.Log) { Write-Host $line }
            $results += $obj
        }
    } catch {
        Write-Host "Error collecting result for $($job.DeviceId): $($_.Exception.Message)" -ForegroundColor Red
        $results += [PSCustomObject]@{
            DeviceID   = $job.DeviceId
            DeviceName = $job.DeviceName
            Status     = "Error"
            ResponseID = ""
            Error      = "Runspace error: $($_.Exception.Message)"
        }
    } finally {
        $job.PowerShell.Dispose()
    }
}

$pool.Close()
$pool.Dispose()

# === Display and save results ===
Write-Host "`n=== Results ===" -ForegroundColor Cyan
$results | Select-Object DeviceID, DeviceName, Status, ResponseID, Error | Format-Table -AutoSize

$resultsCsvPath = "C:\Defender\Results-$(Get-Date -Format 'yyyyMMdd-HHmmss').csv"
$results | Select-Object DeviceID, DeviceName, Status, ResponseID, Error | Export-Csv -Path $resultsCsvPath -NoTypeInformation
Write-Host "Results saved to: $resultsCsvPath" -ForegroundColor Green

$successCount = ($results | Where-Object { $_.Status -eq "Success" }).Count
$errorCount   = ($results | Where-Object { $_.Status -eq "Error" }).Count
$inactiveCount= ($results | Where-Object { $_.Status -eq "Inactive" }).Count
Write-Host "`nSummary: $successCount succeeded, $errorCount failed, $inactiveCount inactive." -ForegroundColor Cyan
Write-Host "`nScript completed." -ForegroundColor Green
