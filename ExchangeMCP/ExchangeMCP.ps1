#Requires -Version 7.2
<#
.SYNOPSIS
    A small, read-only MCP server (stdio) that exposes a fixed list of Exchange Online
    Get- cmdlets to an AI agent such as Claude Code, GitHub Copilot CLI or Codex.
.DESCRIPTION
    - Speaks MCP over stdio: one JSON-RPC message per line on stdin/stdout.
    - Supports the 2026-07-28 protocol (server/discover, per-request _meta) and the
      older initialize handshake (2025-11-25, 2025-06-18, 2025-03-26).
    - Only the cmdlets in $Tools can run, only Get- cmdlets are accepted, and only the
      parameters listed in each tool's schema are passed through.
    - Connects to Exchange Online app-only with a certificate, using these environment variables:
        EXO_APP_ID, EXO_ORGANIZATION (contoso.onmicrosoft.com), EXO_CERT_THUMBPRINT
    - Every tool call is logged to $env:EXO_MCP_LOG (default: %TEMP%\exo-mcp.log).
    - Nothing but MCP messages is ever written to stdout. Logs go to stderr and the log file.
.PARAMETER SkipConnect
    Don't connect to Exchange Online (for testing with stub cmdlets).
#>
[CmdletBinding()]
param(
    [switch]$SkipConnect
)

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'
$ServerName    = 'exo-readonly'
$ServerVersion = '1.0.0'
$ModernVersions = @('2026-07-28')
$LegacyVersions = @('2025-11-25', '2025-06-18', '2025-03-26')
$MaxResults     = 100        # hard cap on rows returned to the model
$MaxChars       = 60000      # hard cap on text returned to the model
$LogFile        = if ($env:EXO_MCP_LOG) { $env:EXO_MCP_LOG } else { Join-Path ([IO.Path]::GetTempPath()) 'exo-mcp.log' }

# ---------------------------------------------------------------------------
# The allowlist. This is the only place that decides what the agent can run.
# ---------------------------------------------------------------------------
$Tools = [ordered]@{
    get_mailbox = @{
        Cmdlet      = 'Get-EXOMailbox'
        Description = 'Get one Exchange Online mailbox by email address, alias or name. Returns type, primary address, aliases, hidden-from-GAL and forwarding settings.'
        Properties  = 'DisplayName','PrimarySmtpAddress','RecipientTypeDetails','EmailAddresses','HiddenFromAddressListsEnabled','ForwardingSmtpAddress','DeliverToMailboxAndForward'
        Fixed       = @{ PropertySets = 'Minimum','Delivery'; Properties = 'HiddenFromAddressListsEnabled' }
        Schema      = @{
            type = 'object'; additionalProperties = $false; required = @('Identity')
            properties = [ordered]@{
                Identity = @{ type = 'string'; description = 'Email address, alias or display name of the mailbox.' }
            }
        }
    }
    get_message_trace = @{
        Cmdlet      = 'Get-MessageTraceV2'
        Description = 'Search Exchange Online message trace (last 90 days, at most 10 days per search). Use it to find whether a message was delivered, failed, quarantined or filtered. Dates are UTC, format yyyy-MM-ddTHH:mm:ssZ.'
        Properties  = 'Received','SenderAddress','RecipientAddress','Subject','Status','MessageTraceId','MessageId','Size','FromIP','ToIP'
        Fixed       = @{ ResultSize = $MaxResults }
        Schema      = @{
            type = 'object'; additionalProperties = $false
            properties = [ordered]@{
                SenderAddress    = @{ type = 'string'; description = 'Sender email address.' }
                RecipientAddress = @{ type = 'string'; description = 'Recipient email address.' }
                StartDate        = @{ type = 'string'; format = 'date-time'; description = 'Start of the search window (UTC). Default: 48 hours ago.' }
                EndDate          = @{ type = 'string'; format = 'date-time'; description = 'End of the search window (UTC). Default: now.' }
                Status           = @{ type = 'string'; enum = @('Delivered','Failed','Pending','Expanded','Quarantined','FilteredAsSpam','GettingStatus'); description = 'Delivery status to filter on.' }
                Subject          = @{ type = 'string'; description = 'Subject text to match. Use with SubjectFilterType.' }
                SubjectFilterType = @{ type = 'string'; enum = @('StartsWith','EndsWith','Contains'); description = 'How Subject is matched. StartsWith is fastest.' }
                MessageId        = @{ type = 'string'; description = 'Internet Message-ID header value, including angle brackets.' }
            }
        }
    }
    get_message_trace_detail = @{
        Cmdlet      = 'Get-MessageTraceDetailV2'
        Description = 'Get the delivery events (receive, spam filter, transport rule, deliver, fail...) for one message to one recipient. Use the MessageTraceId and RecipientAddress from get_message_trace.'
        Properties  = 'Date','Event','Action','Detail'
        Fixed       = @{}
        Schema      = @{
            type = 'object'; additionalProperties = $false; required = @('MessageTraceId','RecipientAddress')
            properties = [ordered]@{
                MessageTraceId   = @{ type = 'string'; description = 'MessageTraceId from get_message_trace.' }
                RecipientAddress = @{ type = 'string'; description = 'The recipient the trace result belongs to.' }
            }
        }
    }
}

# Refuse to start if anyone adds a cmdlet that isn't a Get- cmdlet.
foreach ($name in $Tools.Keys) {
    if ($Tools[$name].Cmdlet -notmatch '^Get-[A-Za-z0-9]+$') {
        throw "Tool '$name' uses '$($Tools[$name].Cmdlet)'. Only Get- cmdlets are allowed."
    }
}

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
$Utf8 = [System.Text.UTF8Encoding]::new($false)
[Console]::InputEncoding  = $Utf8
[Console]::OutputEncoding = $Utf8
$StdOut = [Console]::Out

function Write-Log([string]$Message) {
    $line = '{0:o} {1}' -f (Get-Date), $Message
    [Console]::Error.WriteLine($line)
    try { Add-Content -Path $LogFile -Value $line -Encoding utf8 } catch { }
}

function Send-Message($Message) {
    $StdOut.WriteLine(($Message | ConvertTo-Json -Depth 30 -Compress))
    $StdOut.Flush()
}

function Send-Result($Id, $Result, [bool]$Modern) {
    if ($Modern) { $Result['resultType'] = 'complete' }
    Send-Message ([ordered]@{ jsonrpc = '2.0'; id = $Id; result = $Result })
}

function Send-Error($Id, [int]$Code, [string]$Text, $Data = $null) {
    $err = [ordered]@{ code = $Code; message = $Text }
    if ($null -ne $Data) { $err['data'] = $Data }
    Send-Message ([ordered]@{ jsonrpc = '2.0'; id = $Id; error = $err })
}

$script:Connected = $false
function Connect-Exo {
    if ($script:Connected -or $SkipConnect) { return }
    foreach ($v in 'EXO_APP_ID','EXO_ORGANIZATION','EXO_CERT_THUMBPRINT') {
        if (-not [Environment]::GetEnvironmentVariable($v)) { throw "Environment variable $v is not set." }
    }
    Import-Module ExchangeOnlineManagement -ErrorAction Stop *>&1 | Out-Null
    Connect-ExchangeOnline -AppId $env:EXO_APP_ID -Organization $env:EXO_ORGANIZATION `
        -CertificateThumbprint $env:EXO_CERT_THUMBPRINT -ShowBanner:$false *>&1 | Out-Null
    $script:Connected = $true
    Write-Log "Connected to Exchange Online ($env:EXO_ORGANIZATION)"
}

function Invoke-Tool([string]$Name, $Arguments) {
    $tool   = $Tools[$Name]
    $schema = $tool.Schema
    $params = @{}
    if ($tool.Fixed) { $params += $tool.Fixed }
    if ($null -eq $Arguments) { $Arguments = @{} }

    foreach ($key in $Arguments.Keys) {
        if (-not $schema.properties.Contains($key)) { throw "Unknown argument '$key'." }
        $spec  = $schema.properties[$key]
        $value = $Arguments[$key]
        if ($value -is [datetime]) {
            # Older PowerShell 7 versions turn ISO date strings into DateTime while parsing JSON.
            $value = if ($spec.format -eq 'date-time') { $value.ToUniversalTime().ToString('o') } else { $value.ToString('o') }
        }
        if ($value -isnot [string]) { throw "Argument '$key' must be a string." }
        if ($spec.enum -and $value -notin $spec.enum) { throw "Argument '$key' must be one of: $($spec.enum -join ', ')." }
        if ($spec.format -eq 'date-time') {
            $value = [datetime]::Parse($value, [Globalization.CultureInfo]::InvariantCulture,
                     [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal)
        }
        $params[$key] = $value
    }
    foreach ($req in @($schema.required)) {
        if ($req -and -not $params.ContainsKey($req)) { throw "Missing required argument '$req'." }
    }

    Connect-Exo
    # Run the cmdlet and capture every stream, so nothing reaches stdout.
    $all     = @(& $tool.Cmdlet @params *>&1)
    $errors  = @($all | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] })
    $records = @($all | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] -and
                                       $_ -isnot [System.Management.Automation.WarningRecord] -and
                                       $_ -isnot [System.Management.Automation.InformationRecord] -and
                                       $_ -isnot [System.Management.Automation.VerboseRecord] -and
                                       $_ -isnot [System.Management.Automation.DebugRecord] })
    if ($errors.Count -and -not $records.Count) { throw $errors[0].Exception.Message }

    $rows = @($records | Select-Object -First $MaxResults | Select-Object -Property $tool.Properties)
    $text = if ($rows.Count) { ConvertTo-Json -InputObject $rows -Depth 4 -Compress } else { 'No results.' }
    if ($records.Count -gt $MaxResults) { $text += "`nOnly the first $MaxResults results are shown. Narrow the search." }
    if ($text.Length -gt $MaxChars)     { $text = $text.Substring(0, $MaxChars) + "`n[Output truncated]" }
    return $text
}

function Get-ToolList {
    @(foreach ($name in $Tools.Keys) {
        [ordered]@{
            name        = $name
            description = $Tools[$name].Description
            inputSchema = $Tools[$name].Schema
            annotations = @{ readOnlyHint = $true; destructiveHint = $false; openWorldHint = $false }
        }
    })
}

# ---------------------------------------------------------------------------
# Main loop: read one JSON-RPC message per line until stdin closes.
# ---------------------------------------------------------------------------
# Keep date strings as strings when this PowerShell version allows it (7.5+).
$JsonOptions = @{ AsHashtable = $true; Depth = 30 }
if ((Get-Command ConvertFrom-Json).Parameters.ContainsKey('DateKind')) { $JsonOptions.DateKind = 'String' }

Write-Log "$ServerName $ServerVersion started (PID $PID). Tools: $($Tools.Keys -join ', ')"
$Instructions = 'Read-only Exchange Online tools. Nothing here can change the tenant. Message trace covers the last 90 days, 10 days per search.'

while ($null -ne ($line = [Console]::In.ReadLine())) {
    if (-not $line.Trim()) { continue }
    try { $msg = $line | ConvertFrom-Json @JsonOptions }
    catch { Send-Error $null -32700 'Parse error'; continue }

    $id       = $msg['id']
    $isNotify = -not $msg.ContainsKey('id')
    $method   = [string]$msg['method']
    $p        = if ($msg['params']) { $msg['params'] } else { @{} }
    $meta     = if ($p['_meta']) { $p['_meta'] } else { @{} }
    $version  = $meta['io.modelcontextprotocol/protocolVersion']
    $modern   = [bool]$version

    if ($isNotify) { continue }   # notifications/initialized, notifications/cancelled: nothing to answer

    if ($modern -and $version -notin $ModernVersions) {
        Send-Error $id -32022 'Unsupported protocol version' @{ supported = $ModernVersions + $LegacyVersions; requested = $version }
        continue
    }

    try {
        switch ($method) {
            'initialize' {
                $requested = [string]$p['protocolVersion']
                $agreed = if ($requested -in $LegacyVersions) { $requested } else { $LegacyVersions[0] }
                Send-Result $id ([ordered]@{
                    protocolVersion = $agreed
                    capabilities    = @{ tools = @{ listChanged = $false } }
                    serverInfo      = @{ name = $ServerName; version = $ServerVersion }
                    instructions    = $Instructions
                }) $false
            }
            'server/discover' {
                Send-Result $id ([ordered]@{
                    supportedVersions = $ModernVersions
                    capabilities      = @{ tools = @{ listChanged = $false } }
                    _meta             = @{ 'io.modelcontextprotocol/serverInfo' = @{ name = $ServerName; version = $ServerVersion } }
                    instructions      = $Instructions
                }) $true
            }
            'ping'       { Send-Result $id ([ordered]@{}) $modern }
            'tools/list' { Send-Result $id ([ordered]@{ tools = Get-ToolList }) $modern }
            'tools/call' {
                $name = [string]$p['name']
                if (-not $Tools.Contains($name)) { Send-Error $id -32602 "Unknown tool: $name"; break }
                $argsText = if ($p['arguments']) { $p['arguments'] | ConvertTo-Json -Compress -Depth 5 } else { '{}' }
                Write-Log "CALL $name $argsText"
                try {
                    $text = Invoke-Tool $name $p['arguments']
                    Write-Log "OK   $name ($($text.Length) chars)"
                    Send-Result $id ([ordered]@{ content = @(@{ type = 'text'; text = $text }); isError = $false }) $modern
                }
                catch {
                    Write-Log "FAIL $name $($_.Exception.Message)"
                    Send-Result $id ([ordered]@{ content = @(@{ type = 'text'; text = "Error: $($_.Exception.Message)" }); isError = $true }) $modern
                }
            }
            default { Send-Error $id -32601 "Method not found: $method" }
        }
    }
    catch {
        Write-Log "Internal error on $method`: $($_.Exception.Message)"
        Send-Error $id -32603 'Internal error'
    }
}
Write-Log 'stdin closed, exiting.'
