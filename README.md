# albAccesslog2sql

A PowerShell script that imports AWS Application Load Balancer (ALB) access logs into SQL Server. It parses ALB log lines, converts timestamps to a selected local time zone, optionally filters entries, creates the destination table, and inserts the matching records in batches.

## Requirements

- Windows PowerShell 5.1 or PowerShell 7+
- SQL Server access using a valid connection string
- Permission to create the destination table and insert rows
- AWS ALB access logs in uncompressed `.log` format

AWS commonly delivers ALB logs as `.gz` files. Extract them before running the script. For example, with 7-Zip:

```powershell
& 'C:\Program Files\7-Zip\7z.exe' e 'C:\Logs\*.gz' '-oC:\Logs' -y
```

## Parameters

| Parameter | Type | Default | Description |
|---|---|---|---|
| `-LogDirectory` | `string` | *(required)* | Directory containing ALB `.log` files. Only files directly in this directory are processed. |
| `-ConnectionStringFile` | `string` | *(required)* | Text file containing the SQL Server connection string. |
| `-TableName` | `string` | `ALBAccessLogs` | Destination table name. The table is created if it does not exist. |
| `-BatchSize` | `int` | `50` | Number of records inserted per batch. Values above 56 are reduced to 56 to stay within SQL Server's 2,100-parameter limit. |
| `-TimeZone` | `string` | `Pacific Standard Time` | Windows time zone ID used to create `Timestamp_Local` and interpret time filters. |
| `-StartTime` | `string` | *(none)* | Include entries at or after this time. Interpreted in `-TimeZone`. |
| `-EndTime` | `string` | *(none)* | Include entries at or before this time. Interpreted in `-TimeZone`. |
| `-UrlPathFilter` | `string` | *(none)* | Include entries whose request URL path starts with this value, such as `/api/`. |
| `-StatusCodeFilter` | `int[]` | *(none)* | Include entries with matching ELB status codes, such as `400,404,500`. |
| `-LogFile` | `string` | *(none)* | Optional file that receives a copy of console log messages. |

Use `[System.TimeZoneInfo]::GetSystemTimeZones()` to list valid Windows time zone IDs.

## Connection String

Create a text file containing one SQL Server connection string:

```text
Server=sqlserver.example.com;Database=Performance;Integrated Security=True;TrustServerCertificate=True;
```

SQL authentication is also supported when required:

```text
Server=sqlserver.example.com;Database=Performance;User ID=loader;Password=<password>;TrustServerCertificate=True;
```

The connection string file is read as plain text. Keep it outside source control and protect it with appropriate filesystem permissions.

## Usage

Import all ALB log entries from a directory:

```powershell
.\albAccesslog2sql.ps1 `
  -LogDirectory 'C:\Logs\ALB' `
  -ConnectionStringFile 'C:\secure\sql-connection.txt'
```

Import only selected HTTP error responses:

```powershell
.\albAccesslog2sql.ps1 `
  -LogDirectory 'C:\Logs\ALB' `
  -ConnectionStringFile 'C:\secure\sql-connection.txt' `
  -StatusCodeFilter 400,404,500
```

Import successful API requests during a time window:

```powershell
.\albAccesslog2sql.ps1 `
  -LogDirectory 'C:\Logs\ALB' `
  -ConnectionStringFile 'C:\secure\sql-connection.txt' `
  -StatusCodeFilter 200,201 `
  -UrlPathFilter '/api/' `
  -StartTime '2026-03-17 10:00:00' `
  -EndTime '2026-03-17 18:00:00' `
  -TimeZone 'Pacific Standard Time'
```

Write console output to a log file as well:

```powershell
.\albAccesslog2sql.ps1 `
  -LogDirectory 'C:\Logs\ALB' `
  -ConnectionStringFile 'C:\secure\sql-connection.txt' `
  -TableName 'ALBAccessLogs_Recent' `
  -LogFile 'C:\Logs\ALB\import.log'
```

## Processing Behavior

- Every `.log` file directly under `-LogDirectory` is processed.
- Empty files are skipped.
- ALB log lines are parsed as space-delimited fields with quoted values supported.
- Invalid or incomplete lines are skipped with a warning.
- Timestamps from the ALB logs are treated as UTC; `Timestamp_Local` is converted to `-TimeZone`.
- `-StartTime` and `-EndTime` are interpreted in `-TimeZone` and compared in UTC.
- URL filtering uses the request URL's path and is case-insensitive.
- A table is created when it does not already exist. Existing table rows are not dropped.
- Individual insert-batch failures are logged as warnings and processing continues.

## Destination Table

The default table is `ALBAccessLogs`. It contains an identity `LogId`, source file and line metadata, request and response fields, timing values, status codes, request details, ALB routing fields, the original line in `RawLogLine`, and an `ImportedDate` defaulting to the current SQL Server time.

The main columns include:

- `Timestamp` and `Timestamp_Local`
- `ELB`, `ClientIP`, `ClientPort`, `TargetIP`, and `TargetPort`
- `RequestProcessingTime`, `TargetProcessingTime`, and `ResponseProcessingTime`
- `ELBStatusCode` and `TargetStatusCode`
- `RequestMethod`, `RequestURL`, and `RequestProtocol`
- `UserAgent`, `SSLCipher`, `SSLProtocol`, and `TargetGroupArn`
- `TraceId`, `DomainName`, and `ChosenCertArn`
- `ActionsExecuted`, `RedirectURL`, and `ErrorReason`
- `TargetPortList`, `TargetStatusCodeList`, `Classification`, and `ClassificationReason`
- `RawLogLine` and `ImportedDate`

## Logging and Output

Progress and summary messages are written to the console. When `-LogFile` is supplied, the same messages are appended to that file with timestamps. At completion, the script reports the number of files processed and records imported.

## Notes

- This script is designed for standard AWS ALB access log formats. If AWS adds or changes fields, parsing may need to be updated.
- Use a non-production table and a representative sample of logs when validating a new deployment.
- Do not commit connection files, passwords, extracted logs, or generated log output to GitHub.
