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
$pauseBetweenDevices = 30  # Seconds to wait between devices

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

# Function to cancel a specific active session
function Cancel-ActiveSession {
    param (
        [Parameter(Mandatory=$true)]
        [string]$ActionId,
        [Parameter(Mandatory=$true)]
        [hashtable]$Headers
    )
    
    try {
        $cancelUrl = "https://api.securitycenter.microsoft.com/api/machineactions/$ActionId/cancel"
        $cancelBody = @{
            Comment = "Cancelled by automated script to allow new session to start"
        } | ConvertTo-Json
        
        Invoke-RestMethod -Uri $cancelUrl -Method Post -Headers $Headers -Body $cancelBody | Out-Null
        Write-Host "Session $ActionId successfully cancelled" -ForegroundColor Green
        return $true
    }
    catch {
        $errorDetails = Get-ErrorResponseDetails -ErrorObject $_
        Write-Host "Error cancelling session $ActionId : $($_.Exception.Message)" -ForegroundColor Red
        Write-Host "Response details: $errorDetails" -ForegroundColor Red
        return $false
    }
}

# Function to get new token if needed
function Get-NewToken {
    try {
        $authUrl = "https://login.microsoftonline.com/$tenantId/oauth2/v2.0/token"
        $authBody = @{ 
            client_id = $clientId
            scope = "https://api.securitycenter.microsoft.com/.default"
            client_secret = $clientSecret
            grant_type = "client_credentials" 
        }
        $tokenResponse = Invoke-RestMethod -Uri $authUrl -Method Post -Body $authBody
        return $tokenResponse.access_token
    }
    catch {
        Write-Host "Error retrieving authentication token: $($_.Exception.Message)" -ForegroundColor Red
        return $null
    }
}

# === Authentication === 
# Get an access token for the Microsoft Defender API
Write-Host "Performing authentication..."
$token = Get-NewToken
if ($null -eq $token) {
    Write-Host "Authentication failed. Script aborted." -ForegroundColor Red
    exit
}
$headers = @{ "Authorization" = "Bearer $token"; "Content-Type" = "application/json" }

# === Upload file to library (one-time) ===
Write-Host "Uploading script to library..."

try {
    $libraryUploadUrl = "https://api.securitycenter.microsoft.com/api/libraryfiles"

    # Read file content
    $fileContent = Get-Content -Path $scriptPath -Raw
    if (-not $fileContent) {
        $fileContent = " " # Prevent empty files
    }

    # Create form data for multipart request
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
    
    # Upload file to library
    $response = Invoke-RestMethod -Uri $libraryUploadUrl -Method Post -Headers $uploadHeaders -Body $body
    $libraryFileId = $response.id
    
    Write-Host "File uploaded to library successfully. File ID: $libraryFileId"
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
    
    # Verify CSV has required columns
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

# === Process each device ===
$results = @()
foreach ($device in $devices) {
    $deviceId = $device.DeviceID
    $deviceName = if ($hasDeviceName) { $device.DeviceName } else { "Unknown" }
    
    if (-not $deviceId) {
        Write-Host "Warning: Device without DeviceID skipped." -ForegroundColor Yellow
        continue
    }
    
    Write-Host "`nProcessing device: $deviceId (Name: $deviceName)"
    
    # Ensure a fresh token for each device
    $token = Get-NewToken
    if ($null -eq $token) {
        Write-Host "Could not get valid token, skipping device." -ForegroundColor Red
        $results += [PSCustomObject]@{
            DeviceID = $deviceId
            DeviceName = $deviceName
            Status = "Error"
            Error = "Authentication error"
        }
        continue
    }
    $headers = @{ 
        "Authorization" = "Bearer $token"
        "Content-Type" = "application/json"
    }
    
    # Check if device is active
    try {
        $deviceUrl = "https://api.securitycenter.microsoft.com/api/machines/$deviceId"
        $deviceInfo = Invoke-RestMethod -Uri $deviceUrl -Method Get -Headers $headers
        
        if ($deviceInfo.healthStatus -ne "Active") { 
            Write-Host "Device not active. Skipping." -ForegroundColor Yellow
            $results += [PSCustomObject]@{
                DeviceID = $deviceId
                DeviceName = $deviceName
                Status = "Inactive"
                Error = "Device not active"
            }
            continue
        }
        Write-Host "Device is active, proceeding with script execution."
    }
    catch {
        $errorDetails = Get-ErrorResponseDetails -ErrorObject $_
        Write-Host "Error retrieving device info: $($_.Exception.Message)" -ForegroundColor Red
        Write-Host "Response details: $errorDetails" -ForegroundColor Red
        $results += [PSCustomObject]@{
            DeviceID = $deviceId
            DeviceName = $deviceName
            Status = "Error"
            Error = "Error retrieving device info: $($_.Exception.Message)"
        }
        continue
    }
    
    # Execute script on device with retry mechanism
    $success = $false
    $retryCount = 0
    $errorMsg = ""
    $responseId = ""
    
    while (-not $success -and $retryCount -lt $maxRetries) {
        $retryCount++
        
        try {
            Write-Host "Attempt $retryCount to execute script on $deviceId (Name: $deviceName)..." -ForegroundColor Cyan
            $sessionUrl = "https://api.securitycenter.microsoft.com/api/machines/$deviceId/runliveresponse"
            $sessionBody = @{ 
                "Commands" = @(
                    @{ 
                        "type" = "RunScript"; 
                        "params" = @(
                            @{ 
                                "key" = "ScriptName"; 
                                "value" = $fileName 
                            }
                        ) 
                    }
                ); 
                "Comment" = "Automated live response (attempt $retryCount)" 
            }

            $jsonBody = $sessionBody | ConvertTo-Json -Depth 10
            $sessionResponse = Invoke-RestMethod -Uri $sessionUrl -Method Post -Headers $headers -Body $jsonBody
            
            $responseId = $sessionResponse.id
            Write-Host "Command successfully sent to $deviceId. Response ID: $responseId" -ForegroundColor Green
            $success = $true
        }
        catch {
            $errorDetails = Get-ErrorResponseDetails -ErrorObject $_
            $errorMsg = $_.Exception.Message
            Write-Host "Error executing command on $deviceId (attempt $retryCount): $errorMsg" -ForegroundColor Red
            Write-Host "Response details: $errorDetails" -ForegroundColor Red
            
            # Check for ActiveRequestAlreadyExists error
            if ($errorDetails -match "ActiveRequestAlreadyExists") {
                Write-Host "There is already an active session. Trying to cancel it..." -ForegroundColor Yellow
                $activeActionId = Extract-ActionIdFromError -ErrorMessage $errorDetails
                
                if ($null -ne $activeActionId) {
                    Write-Host "Active session found with ID: $activeActionId"
                    $cancelled = Cancel-ActiveSession -ActionId $activeActionId -Headers $headers
                    
                    if ($cancelled) {
                        Write-Host "Waiting for 45 seconds after cancelling the session..." -ForegroundColor Yellow
                        Start-Sleep -Seconds 45  # Longer wait time after cancellation
                    }
                } else {
                    Write-Host "Could not find action ID in error message. Waiting 60 seconds..." -ForegroundColor Yellow
                    Start-Sleep -Seconds 60
                }
            } else {
                # For other errors, wait proportionally to retry number
                $waitTime = 15 * $retryCount
                Write-Host "Waiting for $waitTime seconds before next attempt..." -ForegroundColor Yellow
                Start-Sleep -Seconds $waitTime
            }
            
            # Refresh token for next attempt
            if ($retryCount -lt $maxRetries) {
                $token = Get-NewToken
                $headers = @{ 
                    "Authorization" = "Bearer $token"
                    "Content-Type" = "application/json"
                }
            }
        }
    }
    
    # Add result
    if ($success) {
        $results += [PSCustomObject]@{
            DeviceID = $deviceId
            DeviceName = $deviceName
            Status = "Success"
            ResponseID = $responseId
            Error = ""
        }
    } else {
        $results += [PSCustomObject]@{
            DeviceID = $deviceId
            DeviceName = $deviceName
            Status = "Error"
            Error = "Error after $maxRetries attempts: $errorMsg"
        }
    }
    
    # Pause between devices
    if ($device -ne $devices[-1]) {  # Skip pause for the last device
        Write-Host "Waiting for $pauseBetweenDevices seconds before next device..." -ForegroundColor Cyan
        Start-Sleep -Seconds $pauseBetweenDevices
    }
}

# Display results
Write-Host "`n=== Results ===" -ForegroundColor Cyan
$results | Format-Table -AutoSize

# Save results
$resultsCsvPath = "C:\Defender\Results-$(Get-Date -Format 'yyyyMMdd-HHmmss').csv"
$results | Export-Csv -Path $resultsCsvPath -NoTypeInformation
Write-Host "Results saved to: $resultsCsvPath" -ForegroundColor Green

Write-Host "`nScript completed." -ForegroundColor Green
