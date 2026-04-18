<#
.SYNOPSIS
    Imports AWS Application Load Balancer (ALB) access logs into SQL Server with filtering by status codes.

.DESCRIPTION
    This script processes AWS ALB access log files and imports the log data into the database.  AWS delivers the 
    logs in a .gz format that PowerShell has trouble reliably extracting.  So, please unzip the files first with 
    a command such as this: 
    "C:\Program Files\7-Zip\7z.exe" e "C:\Logs\*.gz" -o"C:\Logs\" -y" 

.PARAMETER LogDirectory
    Directory containing the AWS load balancer log files (*.log files)

.PARAMETER ConnectionStringFile
    Path to a text file containing the SQL Server connection string

.PARAMETER TableName
    Name of the table to create/use (default: "ALBAccessLogs")

.PARAMETER BatchSize
    Number of records to insert per batch (default: 50, max recommended: 61 due to SQL Server's 2100 parameter limit)

.PARAMETER TimeZone
    Time zone ID for converting timestamps to local time (default: "Pacific Standard Time")
    Use [System.TimeZoneInfo]::GetSystemTimeZones() to see available time zones

.PARAMETER StartTime
    Optional start time filter (in TimeZone specified). Only imports entries with timestamps on or after this time.
    Format: "yyyy-MM-dd HH:mm:ss" or any parseable datetime string

.PARAMETER EndTime
    Optional end time filter (in TimeZone specified). Only imports entries with timestamps before or at this time.
    Format: "yyyy-MM-dd HH:mm:ss" or any parseable datetime string

.PARAMETER UrlPathFilter
    Optional URL path prefix filter (e.g., "/mobile/"). Only imports entries where the URL path starts with this text.
    If not specified, no URL filtering is applied.

.PARAMETER StatusCodeFilter
    Optional array of status codes to filter by (e.g., 400,404,500). Only imports entries with matching ELB status codes.
    If not specified, no status code filtering is applied.

.PARAMETER LogFile
    Optional path to a log file where all output will be written in addition to the console.

.EXAMPLE
    .\albAccesslog2sql.ps1 -LogDirectory "C:\Logs\ALB" -ConnectionStringFile "C:\Config\sqlconnection.txt"

.EXAMPLE
    .\albAccesslog2sql.ps1 -LogDirectory "C:\Logs" -ConnectionStringFile ".\connection.txt" -StatusCodeFilter 400,404,500
    
    Imports only entries with status codes 400, 404, or 500 (error responses)

.EXAMPLE
    .\albAccesslog2sql.ps1 -LogDirectory "C:\Logs" -ConnectionStringFile ".\connection.txt" -StatusCodeFilter 200,201 -UrlPathFilter "/api/"
    
    Imports only successful API requests (status 200 or 201 with URL path starting with /api/)

.EXAMPLE
    .\albAccesslog2sql.ps1 -LogDirectory "C:\Logs" -ConnectionStringFile ".\connection.txt" -StatusCodeFilter 500,502,503,504 -LogFile "errors.log"
    
    Imports only server error responses (5xx codes) and logs all output to errors.log

.EXAMPLE
    .\albAccesslog2sql.ps1 -LogDirectory "C:\Logs" -ConnectionStringFile ".\connection.txt" -StartTime "2026-03-17 10:00:00" -EndTime "2026-03-17 18:00:00"
    
    Imports only entries between 10:00 AM and 6:00 PM in the specified timezone (default: Pacific Standard Time)
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$LogDirectory,
    
    [Parameter(Mandatory = $true)]
    [string]$ConnectionStringFile,
    
    [Parameter(Mandatory = $false)]
    [string]$TableName = "ALBAccessLogs",
    
    [Parameter(Mandatory = $false)]
    [int]$BatchSize = 50,
    
    [Parameter(Mandatory = $false)]
    [string]$TimeZone = "Pacific Standard Time",
    
    [Parameter(Mandatory = $false)]
    [string]$StartTime = $null,
    
    [Parameter(Mandatory = $false)]
    [string]$EndTime = $null,
    
    [Parameter(Mandatory = $false)]
    [string]$UrlPathFilter = $null,
    
    [Parameter(Mandatory = $false)]
    [int[]]$StatusCodeFilter = $null,
    
    [Parameter(Mandatory = $false)]
    [string]$LogFile = $null
)

# Function to write log messages to both console and file
function Write-Log {
    param(
        [string]$Message,
        [string]$Color = "White",
        [string]$LogFilePath = $null
    )
    
    Write-Host $Message -ForegroundColor $Color
    
    if ($LogFilePath) {
        $timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
        "$timestamp - $Message" | Out-File -FilePath $LogFilePath -Append -Encoding UTF8
    }
}

# Function to create SQL connection
function Get-SqlConnection {
    param(
        [string]$ConnectionString
    )
    
    $connection = New-Object System.Data.SqlClient.SqlConnection
    $connection.ConnectionString = $ConnectionString
    return $connection
}

# Function to create the table schema
function New-ALBLogTable {
    param(
        [System.Data.SqlClient.SqlConnection]$Connection,
        [string]$TableName,
        [string]$LogFilePath = $null
    )
    
    $createTableSQL = @"
IF NOT EXISTS (SELECT * FROM sys.tables WHERE name = '$TableName')
BEGIN
    CREATE TABLE [$TableName] (
        [LogId] BIGINT IDENTITY(1,1) PRIMARY KEY,
        [Type] VARCHAR(10),
        [Timestamp] DATETIME2,
        [Timestamp_Local] DATETIME2,
        [FileName] VARCHAR(500),
        [LineNumber] INT,
        [ELB] VARCHAR(255),
        [ClientIP] VARCHAR(45),
        [ClientPort] INT,
        [TargetIP] VARCHAR(45),
        [TargetPort] INT,
        [RequestProcessingTime] FLOAT,
        [TargetProcessingTime] FLOAT,
        [ResponseProcessingTime] FLOAT,
        [ELBStatusCode] INT,
        [TargetStatusCode] VARCHAR(10),
        [ReceivedBytes] BIGINT,
        [SentBytes] BIGINT,
        [RequestMethod] VARCHAR(20),
        [RequestURL] VARCHAR(8000),
        [RequestProtocol] VARCHAR(20),
        [UserAgent] VARCHAR(2000),
        [SSLCipher] VARCHAR(255),
        [SSLProtocol] VARCHAR(50),
        [TargetGroupArn] VARCHAR(500),
        [TraceId] VARCHAR(100),
        [DomainName] VARCHAR(255),
        [ChosenCertArn] VARCHAR(500),
        [MatchedRulePriority] INT,
        [RequestCreationTime] DATETIME2,
        [ActionsExecuted] VARCHAR(500),
        [RedirectURL] VARCHAR(2000),
        [ErrorReason] VARCHAR(500),
        [TargetPortList] VARCHAR(1000),
        [TargetStatusCodeList] VARCHAR(1000),
        [Classification] VARCHAR(100),
        [ClassificationReason] VARCHAR(500),
        [RawLogLine] VARCHAR(MAX),
        [ImportedDate] DATETIME2 DEFAULT GETDATE()
    );
END
"@
    
    $command = $Connection.CreateCommand()
    $command.CommandText = $createTableSQL
    $command.ExecuteNonQuery() | Out-Null
    Write-Log "Table '$TableName' created or already exists." -Color Green -LogFilePath $LogFilePath
}

# Function to parse ALB log line
function Parse-ALBLogLine {
    param(
        [string]$LogLine,
        [string]$FileName,
        [int]$LineNumber,
        [string]$TimeZone,
        [DateTime]$StartTimeUtc = [DateTime]::MinValue,
        [DateTime]$EndTimeUtc = [DateTime]::MaxValue,
        [string]$UrlPathFilter = $null,
        [int[]]$StatusCodeFilter = $null
    )
    
    if ([string]::IsNullOrWhiteSpace($LogLine)) {
        return $null
    }
    
    # ALB logs are space-delimited with quoted fields containing spaces
    # IMPORTANT: Pattern matches quoted strings FIRST to avoid capturing quotes with adjacent text
    $pattern = '"([^"]*)"|([^\s]+)'
    $matches = [regex]::Matches($LogLine, $pattern)
    
    $fields = @()
    foreach ($match in $matches) {
        if ($match.Groups[1].Success) {
            # Group 1 = quoted string content (quotes removed)
            $fields += $match.Groups[1].Value
        } else {
            # Group 2 = unquoted token
            $fields += $match.Groups[2].Value
        }
    }
    
    if ($fields.Count -lt 15) {
        Write-Warning "Invalid log line (insufficient fields): $($LogLine.Substring(0, [Math]::Min(100, $LogLine.Length)))"
        return $null
    }
    
    try {
        # Helper function to safely parse integers
        $safeParseInt = {
            param($value, $default = 0)
            if ([string]::IsNullOrEmpty($value) -or $value -eq '-') {
                return $default
            }
            try {
                return [int]$value
            } catch {
                return $default
            }
        }
        
        # Helper function to safely parse doubles
        $safeParseDouble = {
            param($value, $default = 0.0)
            if ([string]::IsNullOrEmpty($value) -or $value -eq '-') {
                return $default
            }
            try {
                return [double]$value
            } catch {
                return $default
            }
        }
        
        # Helper function to safely parse longs
        $safeParseLong = {
            param($value, $default = 0)
            if ([string]::IsNullOrEmpty($value) -or $value -eq '-') {
                return $default
            }
            try {
                return [long]$value
            } catch {
                return $default
            }
        }
        
        # Parse client:port and target:port
        $clientParts = $fields[3] -split ':'
        $targetParts = $fields[4] -split ':'
        
        # Parse request line (method, URL, protocol)
        $requestParts = $fields[12] -split ' ', 3
        
        # Parse timestamp (field 1)
        $timestamp = $null
        $timestampLocal = $null
        if (![string]::IsNullOrEmpty($fields[1]) -and $fields[1] -ne '-') {
            try {
                # Parse as UTC (the 'Z' suffix indicates UTC/Zulu time)
                $timestamp = [DateTime]::Parse($fields[1], $null, [System.Globalization.DateTimeStyles]::RoundtripKind)
                
                # Ensure the timestamp is treated as UTC
                if ($timestamp.Kind -ne [System.DateTimeKind]::Utc) {
                    $timestamp = [DateTime]::SpecifyKind($timestamp, [System.DateTimeKind]::Utc)
                }
                
                # Apply time range filter (comparing UTC timestamps)
                if ($timestamp -lt $StartTimeUtc -or $timestamp -gt $EndTimeUtc) {
                    return $null
                }
                
                # Convert to specified timezone
                if ($timestamp -and ![string]::IsNullOrWhiteSpace($TimeZone)) {
                    try {
                        $tz = [System.TimeZoneInfo]::FindSystemTimeZoneById($TimeZone)
                        
                        # Convert to target timezone
                        $timestampLocal = [System.TimeZoneInfo]::ConvertTimeFromUtc($timestamp, $tz)
                    } catch {
                        # If timezone conversion fails, log it once per file (not per line)
                        if ($script:timezoneWarningShown -ne $true) {
                            Write-Warning "Invalid timezone '$TimeZone'. Use [System.TimeZoneInfo]::GetSystemTimeZones() to see valid IDs."
                            $script:timezoneWarningShown = $true
                        }
                        $timestampLocal = $null
                    }
                }
            } catch {
                $timestamp = $null
            }
        }
        
        # Parse request creation time (field 20)
        $requestCreationTime = $null
        if ($fields.Count -gt 20 -and ![string]::IsNullOrEmpty($fields[20]) -and $fields[20] -ne '-') {
            try {
                $requestCreationTime = [DateTime]::Parse($fields[20])
            } catch {
                $requestCreationTime = $null
            }
        }
        
        $logEntry = @{
            Type = $fields[0]
            Timestamp = $timestamp
            Timestamp_Local = $timestampLocal
            FileName = $FileName
            LineNumber = $LineNumber
            ELB = $fields[2]
            ClientIP = if ($clientParts.Count -gt 0) { $clientParts[0] } else { $null }
            ClientPort = if ($clientParts.Count -gt 1) { & $safeParseInt $clientParts[1] } else { 0 }
            TargetIP = if ($targetParts.Count -gt 0) { $targetParts[0] } else { $null }
            TargetPort = if ($targetParts.Count -gt 1) { & $safeParseInt $targetParts[1] } else { 0 }
            RequestProcessingTime = & $safeParseDouble $fields[5]
            TargetProcessingTime = & $safeParseDouble $fields[6]
            ResponseProcessingTime = & $safeParseDouble $fields[7]
            ELBStatusCode = & $safeParseInt $fields[8]
            TargetStatusCode = if ($fields[9] -ne '-') { $fields[9] } else { $null }
            ReceivedBytes = & $safeParseLong $fields[10]
            SentBytes = & $safeParseLong $fields[11]
            RequestMethod = if ($requestParts.Count -ge 1 -and $requestParts[0] -ne '-') { $requestParts[0] } else { $null }
            RequestURL = if ($requestParts.Count -ge 2 -and $requestParts[1] -ne '-') { $requestParts[1] } else { $null }
            RequestProtocol = if ($requestParts.Count -ge 3 -and $requestParts[2] -ne '-') { $requestParts[2] } else { $null }
            UserAgent = if ($fields.Count -gt 13 -and $fields[13] -ne '-') { $fields[13] } else { $null }
            SSLCipher = if ($fields.Count -gt 14 -and $fields[14] -ne '-') { $fields[14] } else { $null }
            SSLProtocol = if ($fields.Count -gt 15 -and $fields[15] -ne '-') { $fields[15] } else { $null }
            TargetGroupArn = if ($fields.Count -gt 16 -and $fields[16] -ne '-') { $fields[16] } else { $null }
            TraceId = if ($fields.Count -gt 17 -and $fields[17] -ne '-') { $fields[17] } else { $null }
            DomainName = if ($fields.Count -gt 18 -and $fields[18] -ne '-') { $fields[18] } else { $null }
            ChosenCertArn = if ($fields.Count -gt 19 -and $fields[19] -ne '-') { $fields[19] } else { $null }
            MatchedRulePriority = if ($fields.Count -gt 20) { & $safeParseInt $fields[20] } else { 0 }
            RequestCreationTime = $requestCreationTime
            ActionsExecuted = if ($fields.Count -gt 22 -and $fields[22] -ne '-') { $fields[22] } else { $null }
            RedirectURL = if ($fields.Count -gt 23 -and $fields[23] -ne '-') { $fields[23] } else { $null }
            ErrorReason = if ($fields.Count -gt 24 -and $fields[24] -ne '-') { $fields[24] } else { $null }
            TargetPortList = if ($fields.Count -gt 25 -and $fields[25] -ne '-') { $fields[25] } else { $null }
            TargetStatusCodeList = if ($fields.Count -gt 26 -and $fields[26] -ne '-') { $fields[26] } else { $null }
            Classification = if ($fields.Count -gt 27 -and $fields[27] -ne '-') { $fields[27] } else { $null }
            ClassificationReason = if ($fields.Count -gt 28 -and $fields[28] -ne '-') { $fields[28] } else { $null }
            RawLogLine = $LogLine
        }
        
        # Apply status code filter if specified
        if ($StatusCodeFilter) {
            if ($logEntry['ELBStatusCode'] -notin $StatusCodeFilter) {
                return $null
            }
        }
        
        # Apply URL path filter if specified
        if ($UrlPathFilter) {
            if ($logEntry['RequestURL']) {
                try {
                    $uri = [System.Uri]::new($logEntry['RequestURL'])
                    $path = $uri.AbsolutePath
                    if (-not $path.StartsWith($UrlPathFilter, [System.StringComparison]::OrdinalIgnoreCase)) {
                        return $null
                    }
                } catch {
                    # If URL parsing fails, skip this entry
                    return $null
                }
            } else {
                # No URL, skip if filter is specified
                return $null
            }
        }
        
        return $logEntry
    } catch {
        Write-Warning "Error parsing log line: $_"
        Write-Warning "Line: $($LogLine.Substring(0, [Math]::Min(100, $LogLine.Length)))"
        return $null
    }
}

# Function to insert log entries in batches
function Import-LogEntries {
    param(
        [System.Data.SqlClient.SqlConnection]$Connection,
        [string]$TableName,
        [array]$LogEntries,
        [int]$BatchSize,
        [string]$LogFilePath = $null
    )
    
    $totalRecords = $LogEntries.Count
    $recordsProcessed = 0
    $recordsInserted = 0
    
    # Validate batch size against SQL Server parameter limit (2100 parameters)
    # Each record uses 37 parameters, so max is floor(2100/37) = 56
    $maxBatchSize = [Math]::Floor(2100 / 37)
    if ($BatchSize -gt $maxBatchSize) {
        Write-Warning "BatchSize of $BatchSize exceeds SQL Server parameter limit. Reducing to $maxBatchSize"
        $BatchSize = $maxBatchSize
    }
    
    Write-Log "Importing $totalRecords log entries (batch size: $BatchSize)..." -Color Cyan -LogFilePath $LogFilePath
    
    for ($i = 0; $i -lt $totalRecords; $i += $BatchSize) {
        $batch = $LogEntries[$i..[Math]::Min($i + $BatchSize - 1, $totalRecords - 1)]
        
        $insertSQL = @"
INSERT INTO [$TableName] (
    [Type], [Timestamp], [Timestamp_Local], [FileName], [LineNumber], [ELB], [ClientIP], [ClientPort], [TargetIP], [TargetPort],
    [RequestProcessingTime], [TargetProcessingTime], [ResponseProcessingTime],
    [ELBStatusCode], [TargetStatusCode], [ReceivedBytes], [SentBytes],
    [RequestMethod], [RequestURL], [RequestProtocol], [UserAgent],
    [SSLCipher], [SSLProtocol], [TargetGroupArn], [TraceId],
    [DomainName], [ChosenCertArn], [MatchedRulePriority], [RequestCreationTime],
    [ActionsExecuted], [RedirectURL], [ErrorReason], [TargetPortList],
    [TargetStatusCodeList], [Classification], [ClassificationReason], [RawLogLine]
) VALUES
"@
        
        $values = @()
        $paramIndex = 0
        foreach ($entry in $batch) {
            $values += @"
(
    @Type$paramIndex, @Timestamp$paramIndex, @Timestamp_Local$paramIndex, @FileName$paramIndex, @LineNumber$paramIndex, @ELB$paramIndex, @ClientIP$paramIndex, @ClientPort$paramIndex, @TargetIP$paramIndex, @TargetPort$paramIndex,
    @RequestProcessingTime$paramIndex, @TargetProcessingTime$paramIndex, @ResponseProcessingTime$paramIndex,
    @ELBStatusCode$paramIndex, @TargetStatusCode$paramIndex, @ReceivedBytes$paramIndex, @SentBytes$paramIndex,
    @RequestMethod$paramIndex, @RequestURL$paramIndex, @RequestProtocol$paramIndex, @UserAgent$paramIndex,
    @SSLCipher$paramIndex, @SSLProtocol$paramIndex, @TargetGroupArn$paramIndex, @TraceId$paramIndex,
    @DomainName$paramIndex, @ChosenCertArn$paramIndex, @MatchedRulePriority$paramIndex, @RequestCreationTime$paramIndex,
    @ActionsExecuted$paramIndex, @RedirectURL$paramIndex, @ErrorReason$paramIndex, @TargetPortList$paramIndex,
    @TargetStatusCodeList$paramIndex, @Classification$paramIndex, @ClassificationReason$paramIndex, @RawLogLine$paramIndex
)
"@
            $paramIndex++
        }
        
        $insertSQL += $values -join ",`n"
        
        $command = $Connection.CreateCommand()
        $command.CommandText = $insertSQL
        
        $paramIndex = 0
        foreach ($entry in $batch) {
            $command.Parameters.AddWithValue("@Type$paramIndex", [string]$entry['Type']) | Out-Null
            $command.Parameters.AddWithValue("@Timestamp$paramIndex", $(if ($entry['Timestamp']) { $entry['Timestamp'] } else { [DBNull]::Value })) | Out-Null
            $command.Parameters.AddWithValue("@Timestamp_Local$paramIndex", $(if ($entry['Timestamp_Local']) { $entry['Timestamp_Local'] } else { [DBNull]::Value })) | Out-Null
            $command.Parameters.AddWithValue("@FileName$paramIndex", $(if (![string]::IsNullOrEmpty($entry['FileName'])) { $entry['FileName'] } else { [DBNull]::Value })) | Out-Null
            $command.Parameters.AddWithValue("@LineNumber$paramIndex", [int]$entry['LineNumber']) | Out-Null
            $command.Parameters.AddWithValue("@ELB$paramIndex", [string]$entry['ELB']) | Out-Null
            $command.Parameters.AddWithValue("@ClientIP$paramIndex", $(if ($entry['ClientIP']) { $entry['ClientIP'] } else { [DBNull]::Value })) | Out-Null
            $command.Parameters.AddWithValue("@ClientPort$paramIndex", [int]$entry['ClientPort']) | Out-Null
            $command.Parameters.AddWithValue("@TargetIP$paramIndex", $(if ($entry['TargetIP']) { $entry['TargetIP'] } else { [DBNull]::Value })) | Out-Null
            $command.Parameters.AddWithValue("@TargetPort$paramIndex", [int]$entry['TargetPort']) | Out-Null
            $command.Parameters.AddWithValue("@RequestProcessingTime$paramIndex", [double]$entry['RequestProcessingTime']) | Out-Null
            $command.Parameters.AddWithValue("@TargetProcessingTime$paramIndex", [double]$entry['TargetProcessingTime']) | Out-Null
            $command.Parameters.AddWithValue("@ResponseProcessingTime$paramIndex", [double]$entry['ResponseProcessingTime']) | Out-Null
            $command.Parameters.AddWithValue("@ELBStatusCode$paramIndex", [int]$entry['ELBStatusCode']) | Out-Null
            $command.Parameters.AddWithValue("@TargetStatusCode$paramIndex", $(if ($entry['TargetStatusCode']) { $entry['TargetStatusCode'] } else { [DBNull]::Value })) | Out-Null
            $command.Parameters.AddWithValue("@ReceivedBytes$paramIndex", [long]$entry['ReceivedBytes']) | Out-Null
            $command.Parameters.AddWithValue("@SentBytes$paramIndex", [long]$entry['SentBytes']) | Out-Null
            $command.Parameters.AddWithValue("@RequestMethod$paramIndex", $(if (![string]::IsNullOrEmpty($entry['RequestMethod'])) { $entry['RequestMethod'] } else { [DBNull]::Value })) | Out-Null
            $command.Parameters.AddWithValue("@RequestURL$paramIndex", $(if (![string]::IsNullOrEmpty($entry['RequestURL'])) { $entry['RequestURL'] } else { [DBNull]::Value })) | Out-Null
            $command.Parameters.AddWithValue("@RequestProtocol$paramIndex", $(if (![string]::IsNullOrEmpty($entry['RequestProtocol'])) { $entry['RequestProtocol'] } else { [DBNull]::Value })) | Out-Null
            $command.Parameters.AddWithValue("@UserAgent$paramIndex", $(if (![string]::IsNullOrEmpty($entry['UserAgent'])) { $entry['UserAgent'] } else { [DBNull]::Value })) | Out-Null
            $command.Parameters.AddWithValue("@SSLCipher$paramIndex", $(if (![string]::IsNullOrEmpty($entry['SSLCipher'])) { $entry['SSLCipher'] } else { [DBNull]::Value })) | Out-Null
            $command.Parameters.AddWithValue("@SSLProtocol$paramIndex", $(if (![string]::IsNullOrEmpty($entry['SSLProtocol'])) { $entry['SSLProtocol'] } else { [DBNull]::Value })) | Out-Null
            $command.Parameters.AddWithValue("@TargetGroupArn$paramIndex", $(if (![string]::IsNullOrEmpty($entry['TargetGroupArn'])) { $entry['TargetGroupArn'] } else { [DBNull]::Value })) | Out-Null
            $command.Parameters.AddWithValue("@TraceId$paramIndex", $(if (![string]::IsNullOrEmpty($entry['TraceId'])) { $entry['TraceId'] } else { [DBNull]::Value })) | Out-Null
            $command.Parameters.AddWithValue("@DomainName$paramIndex", $(if (![string]::IsNullOrEmpty($entry['DomainName'])) { $entry['DomainName'] } else { [DBNull]::Value })) | Out-Null
            $command.Parameters.AddWithValue("@ChosenCertArn$paramIndex", $(if (![string]::IsNullOrEmpty($entry['ChosenCertArn'])) { $entry['ChosenCertArn'] } else { [DBNull]::Value })) | Out-Null
            $command.Parameters.AddWithValue("@MatchedRulePriority$paramIndex", [int]$entry['MatchedRulePriority']) | Out-Null
            $command.Parameters.AddWithValue("@RequestCreationTime$paramIndex", $(if ($entry['RequestCreationTime']) { $entry['RequestCreationTime'] } else { [DBNull]::Value })) | Out-Null
            $command.Parameters.AddWithValue("@ActionsExecuted$paramIndex", $(if (![string]::IsNullOrEmpty($entry['ActionsExecuted'])) { $entry['ActionsExecuted'] } else { [DBNull]::Value })) | Out-Null
            $command.Parameters.AddWithValue("@RedirectURL$paramIndex", $(if (![string]::IsNullOrEmpty($entry['RedirectURL'])) { $entry['RedirectURL'] } else { [DBNull]::Value })) | Out-Null
            $command.Parameters.AddWithValue("@ErrorReason$paramIndex", $(if (![string]::IsNullOrEmpty($entry['ErrorReason'])) { $entry['ErrorReason'] } else { [DBNull]::Value })) | Out-Null
            $command.Parameters.AddWithValue("@TargetPortList$paramIndex", $(if (![string]::IsNullOrEmpty($entry['TargetPortList'])) { $entry['TargetPortList'] } else { [DBNull]::Value })) | Out-Null
            $command.Parameters.AddWithValue("@TargetStatusCodeList$paramIndex", $(if (![string]::IsNullOrEmpty($entry['TargetStatusCodeList'])) { $entry['TargetStatusCodeList'] } else { [DBNull]::Value })) | Out-Null
            $command.Parameters.AddWithValue("@Classification$paramIndex", $(if (![string]::IsNullOrEmpty($entry['Classification'])) { $entry['Classification'] } else { [DBNull]::Value })) | Out-Null
            $command.Parameters.AddWithValue("@ClassificationReason$paramIndex", $(if (![string]::IsNullOrEmpty($entry['ClassificationReason'])) { $entry['ClassificationReason'] } else { [DBNull]::Value })) | Out-Null
            $command.Parameters.AddWithValue("@RawLogLine$paramIndex", [string]$entry['RawLogLine']) | Out-Null
            
            $paramIndex++
        }
        
        try {
            $rowsAffected = $command.ExecuteNonQuery()
            $recordsInserted += $rowsAffected
            $recordsProcessed += $batch.Count
            
            $percentComplete = [Math]::Round(($recordsProcessed / $totalRecords) * 100, 2)
            Write-Progress -Activity "Importing log entries" -Status "$percentComplete% Complete ($recordsInserted inserted)" -PercentComplete $percentComplete
        } catch {
            Write-Warning "Error inserting batch: $_"
        }
    }
    
    Write-Progress -Activity "Importing log entries" -Completed
    Write-Log "Successfully inserted $recordsInserted of $totalRecords records." -Color Green -LogFilePath $LogFilePath
}

# Main script execution
try {
    Write-Log "`n=== AWS ALB Log Importer ===" -Color Cyan -LogFilePath $LogFile
    Write-Log "Log Directory: $LogDirectory" -Color White -LogFilePath $LogFile
    Write-Log "Connection String File: $ConnectionStringFile" -Color White -LogFilePath $LogFile
    Write-Log "Table: $TableName" -Color White -LogFilePath $LogFile
    Write-Log "Batch Size: $BatchSize" -Color White -LogFilePath $LogFile
    Write-Log "Time Zone: $TimeZone" -Color White -LogFilePath $LogFile
    
    # Get timezone info for conversion
    $tz = $null
    try {
        $tz = [System.TimeZoneInfo]::FindSystemTimeZoneById($TimeZone)
    } catch {
        throw "Invalid TimeZone: $TimeZone. Use [System.TimeZoneInfo]::GetSystemTimeZones() to see valid IDs."
    }
    
    # Parse and validate time filters (interpret as local timezone, convert to UTC for comparison)
    $startTimeUtc = [DateTime]::MinValue
    $endTimeUtc = [DateTime]::MaxValue
    
    if (![string]::IsNullOrWhiteSpace($StartTime)) {
        try {
            $startTimeLocal = [DateTime]::Parse($StartTime)
            # Convert from specified timezone to UTC
            $startTimeUtc = [System.TimeZoneInfo]::ConvertTimeToUtc($startTimeLocal, $tz)
            Write-Log "Start Time Filter: $($startTimeLocal.ToString('yyyy-MM-dd HH:mm:ss')) $TimeZone (UTC: $($startTimeUtc.ToString('yyyy-MM-dd HH:mm:ss')))" -Color White -LogFilePath $LogFile
        } catch {
            throw "Invalid StartTime format: $StartTime. Use format: yyyy-MM-dd HH:mm:ss"
        }
    }
    
    if (![string]::IsNullOrWhiteSpace($EndTime)) {
        try {
            $endTimeLocal = [DateTime]::Parse($EndTime)
            # Convert from specified timezone to UTC
            $endTimeUtc = [System.TimeZoneInfo]::ConvertTimeToUtc($endTimeLocal, $tz)
            Write-Log "End Time Filter: $($endTimeLocal.ToString('yyyy-MM-dd HH:mm:ss')) $TimeZone (UTC: $($endTimeUtc.ToString('yyyy-MM-dd HH:mm:ss')))" -Color White -LogFilePath $LogFile
        } catch {
            throw "Invalid EndTime format: $EndTime. Use format: yyyy-MM-dd HH:mm:ss"
        }
    }
    
    # Validate time range
    if ($startTimeUtc -gt $endTimeUtc) {
        throw "StartTime cannot be after EndTime"
    }
    
    if ($UrlPathFilter) {
        Write-Log "URL Path Filter: $UrlPathFilter" -Color White -LogFilePath $LogFile
    }
    if ($StatusCodeFilter) {
        Write-Log "Status Code Filter: $($StatusCodeFilter -join ', ')" -Color White -LogFilePath $LogFile
    }
    if ($LogFile) {
        Write-Log "Log File: $LogFile" -Color White -LogFilePath $LogFile
    }
    Write-Log "" -Color White -LogFilePath $LogFile
    
    # Validate log directory
    if (-not (Test-Path $LogDirectory)) {
        throw "Log directory not found: $LogDirectory"
    }
    
    # Validate and read connection string file
    if (-not (Test-Path $ConnectionStringFile)) {
        throw "Connection string file not found: $ConnectionStringFile"
    }
    
    Write-Log "Reading connection string..." -Color Cyan -LogFilePath $LogFile
    $connectionString = Get-Content -Path $ConnectionStringFile -Raw
    $connectionString = $connectionString.Trim()
    
    if ([string]::IsNullOrWhiteSpace($connectionString)) {
        throw "Connection string file is empty: $ConnectionStringFile"
    }
    
    Write-Log "Connection string loaded successfully" -Color Green -LogFilePath $LogFile
    
    # Get log files
    Write-Log "`nScanning for log files..." -Color Cyan -LogFilePath $LogFile
    $logFiles = Get-ChildItem -Path $LogDirectory -Filter "*.log" -File
    
    if ($logFiles.Count -eq 0) {
        throw "No log files found in $LogDirectory"
    }
    
    Write-Log "Found $($logFiles.Count) log file(s)" -Color Green -LogFilePath $LogFile
    
    # Connect to SQL Server
    Write-Log "`nConnecting to SQL Server..." -Color Cyan -LogFilePath $LogFile
    $connection = Get-SqlConnection -ConnectionString $connectionString
    $connection.Open()
    Write-Log "Connected successfully" -Color Green -LogFilePath $LogFile
    
    # Create table
    Write-Log "`nCreating table schema..." -Color Cyan -LogFilePath $LogFile
    New-ALBLogTable -Connection $connection -TableName $TableName -LogFilePath $LogFile
    
    # Parse and import logs
    Write-Log "`nProcessing log files..." -Color Cyan -LogFilePath $LogFile
    
    $totalRecordsImported = 0
    $filesProcessed = 0
    
    foreach ($currentlogFile in $logFiles) {
        Write-Log "`nProcessing file: $($currentlogFile.Name)" -Color White -LogFilePath $LogFile
        
        # Check file size before reading
        $fileSize = (Get-Item $currentlogFile.FullName).Length
        Write-Log "  File size: $fileSize bytes" -Color White -LogFilePath $LogFile
        
        if ($fileSize -eq 0) {
            Write-Warning "  File is empty, skipping"
            continue
        }
        
        $lines = Get-Content -Path $currentlogFile.FullName -Encoding UTF8
        
        Write-Log "  Read $($lines.Count) lines from file" -Color White -LogFilePath $LogFile
        
        $fileLogEntries = @()
        $lineNumber = 0
        foreach ($line in $lines) {
            $lineNumber++
            $entry = Parse-ALBLogLine -LogLine $line -FileName $currentlogFile.Name -LineNumber $lineNumber -TimeZone $TimeZone -StartTimeUtc $startTimeUtc -EndTimeUtc $endTimeUtc -UrlPathFilter $UrlPathFilter -StatusCodeFilter $StatusCodeFilter
            if ($entry) {
                $fileLogEntries += $entry
            }
        }
        
        Write-Log "  Parsed $($fileLogEntries.Count) valid log entries" -Color White -LogFilePath $LogFile
        
        if ($fileLogEntries.Count -gt 0) {
            Import-LogEntries -Connection $connection -TableName $TableName -LogEntries $fileLogEntries -BatchSize $BatchSize -LogFilePath $LogFile
            $totalRecordsImported += $fileLogEntries.Count
        } else {
            Write-Log "  No valid log entries to import from this file" -Color Yellow -LogFilePath $LogFile
        }
        
        $filesProcessed++
    }
    
    # Close connection
    $connection.Close()
    
    Write-Log "`n=== Import Complete ===" -Color Green -LogFilePath $LogFile
    Write-Log "Total files processed: $filesProcessed" -Color White -LogFilePath $LogFile
    Write-Log "Total records imported: $totalRecordsImported" -Color White -LogFilePath $LogFile
    
} catch {
    Write-Log "`nERROR: $_" -Color Red -LogFilePath $LogFile
    Write-Host $_.ScriptStackTrace -ForegroundColor Red
    exit 1
} finally {
    if ($connection -and $connection.State -eq 'Open') {
        $connection.Close()
    }
}
