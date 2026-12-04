param(
    [switch]$Quiet,
    [switch]$ForceLogin
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:BaseDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$script:ConfigPath = Join-Path $script:BaseDir 'config.json'
$script:CredentialPath = Join-Path $script:BaseDir 'credential.clixml'
$script:LogPath = Join-Path $script:BaseDir 'login.log'

function Write-Log {
    param(
        [string]$Message,
        [string]$Level = 'INFO'
    )

    $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level.ToUpperInvariant(), $Message
    Add-Content -LiteralPath $script:LogPath -Value $line -Encoding UTF8
    if (-not $Quiet) {
        Write-Host $line
    }
}

function Load-Config {
    if (-not (Test-Path -LiteralPath $script:ConfigPath)) {
        throw "Missing config file: $script:ConfigPath"
    }

    return Get-Content -LiteralPath $script:ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
}

function Save-Config {
    param([psobject]$Config)

    $Config | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $script:ConfigPath -Encoding UTF8
}

function Load-Credential {
    if (-not (Test-Path -LiteralPath $script:CredentialPath)) {
        throw "Missing credential file: $script:CredentialPath"
    }

    return Import-Clixml -LiteralPath $script:CredentialPath
}

function Get-PlainTextPassword {
    param([securestring]$SecurePassword)

    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($SecurePassword)
    try {
        return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
    }
    finally {
        if ($bstr -ne [IntPtr]::Zero) {
            [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
        }
    }
}

function Get-PropertySafely {
    param(
        [psobject]$Object,
        [string]$PropertyName,
        $DefaultValue = $null
    )

    if ($null -ne $Object -and $null -ne $Object.PSObject -and $Object.PSObject.Properties.Name -contains $PropertyName) {
        return $Object.$PropertyName
    }
    return $DefaultValue
}

function Invoke-CurlDirect {
    param([string[]]$Arguments)

    $curl = Get-Command curl.exe -ErrorAction SilentlyContinue
    if (-not $curl) {
        throw 'curl.exe was not found.'
    }

    $proxyEnvNames = @(
        'HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY', 'NO_PROXY',
        'http_proxy', 'https_proxy', 'all_proxy', 'no_proxy'
    )
    $savedEnv = @{}
    $raw = @()
    $exitCode = 0
    foreach ($name in $proxyEnvNames) {
        $savedEnv[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
        [Environment]::SetEnvironmentVariable($name, $null, 'Process')
    }

    try {
        $raw = & $curl.Source @Arguments 2>&1
        $exitCode = $LASTEXITCODE
    }
    finally {
        foreach ($name in $proxyEnvNames) {
            [Environment]::SetEnvironmentVariable($name, $savedEnv[$name], 'Process')
        }
    }

    if ($exitCode -ne 0) {
        throw "curl failed: $($raw | Out-String)"
    }

    return $raw
}

function Get-EndpointHost {
    param([string]$Endpoint)

    if (-not $Endpoint) {
        return ''
    }

    $text = $Endpoint.Trim()
    if ($text -match '^[a-z][a-z0-9+.-]*://') {
        try {
            return ([uri]$text).Host
        }
        catch {
            return ''
        }
    }

    return (($text -split '/', 2)[0] -split ':', 2)[0]
}

function Get-IPv4Literal {
    param([string]$HostOrEndpoint)

    $hostName = Get-EndpointHost -Endpoint $HostOrEndpoint
    if (-not $hostName) {
        return ''
    }

    $ipAddress = $null
    if ([System.Net.IPAddress]::TryParse($hostName, [ref]$ipAddress) -and
        $ipAddress.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork) {
        return $hostName
    }

    return ''
}

function Get-InterfaceDefaultGateway {
    param([int]$InterfaceIndex)

    if (-not $InterfaceIndex) {
        return ''
    }

    try {
        $route = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -InterfaceIndex $InterfaceIndex -ErrorAction SilentlyContinue |
            Where-Object { $_.NextHop -and $_.NextHop -ne '0.0.0.0' } |
            Sort-Object RouteMetric, InterfaceMetric |
            Select-Object -First 1
        if ($route) {
            return [string]$route.NextHop
        }
    }
    catch {
    }

    return ''
}

function Add-TemporaryHostRoute {
    param(
        [string]$HostOrEndpoint,
        [string]$GatewayIp,
        [int]$InterfaceIndex
    )

    $targetIp = Get-IPv4Literal -HostOrEndpoint $HostOrEndpoint
    if (-not $targetIp -or -not $GatewayIp -or -not $InterfaceIndex) {
        return
    }

    try {
        $currentRoute = Find-NetRoute -RemoteIPAddress $targetIp -ErrorAction SilentlyContinue |
            Sort-Object RouteMetric, InterfaceMetric |
            Select-Object -First 1
        if ($currentRoute -and [int]$currentRoute.InterfaceIndex -eq $InterfaceIndex) {
            return
        }
    }
    catch {
    }

    try {
        $existingHostRoute = Get-NetRoute -DestinationPrefix "$targetIp/32" -InterfaceIndex $InterfaceIndex -ErrorAction SilentlyContinue |
            Where-Object { $_.NextHop -eq $GatewayIp } |
            Select-Object -First 1
        if ($existingHostRoute) {
            return
        }
    }
    catch {
    }

    try {
        $routeOutput = & route.exe ADD $targetIp MASK 255.255.255.255 $GatewayIp METRIC 1 IF $InterfaceIndex 2>&1 | Out-String
        if ($LASTEXITCODE -eq 0) {
            Write-Log -Message ("Added temporary direct route for {0} via gateway {1} on interface {2}." -f $targetIp, $GatewayIp, $InterfaceIndex)
        }
        else {
            Write-Log -Level 'WARN' -Message ("Could not add direct route for {0}. Run as administrator if TUN still captures campus traffic. {1}" -f $targetIp, $routeOutput.Trim())
        }
    }
    catch {
        Write-Log -Level 'WARN' -Message ("Could not add direct route for {0}: {1}" -f $targetIp, $_.Exception.Message)
    }
}

function Initialize-DirectCampusRoutes {
    param(
        [psobject]$Context,
        [psobject]$Config
    )

    $interfaceIndex = [int](Get-PropertySafely -Object $Context -PropertyName 'InterfaceIndex' -DefaultValue 0)
    $gatewayIp = [string](Get-PropertySafely -Object $Context -PropertyName 'Gateway' -DefaultValue '')
    if (-not $gatewayIp -and $interfaceIndex) {
        $gatewayIp = Get-InterfaceDefaultGateway -InterfaceIndex $interfaceIndex
    }

    if (-not $gatewayIp -or -not $interfaceIndex) {
        return
    }

    $targets = @(
        (Get-PropertySafely -Object $Config -PropertyName 'portalHost' -DefaultValue ''),
        (Get-PropertySafely -Object $Config -PropertyName 'eportalHost' -DefaultValue ''),
        '10.200.253.5'
    ) | Where-Object { $_ } | Select-Object -Unique

    foreach ($target in $targets) {
        Add-TemporaryHostRoute -HostOrEndpoint ([string]$target) -GatewayIp $gatewayIp -InterfaceIndex $interfaceIndex
    }
}

function Get-ConnectedWifiSsid {
    param([string]$InterfaceName)

    try {
        $raw = & netsh.exe wlan show interfaces 2>&1
        $inTargetInterface = -not $InterfaceName
        $sawInterfaceName = $false

        foreach ($line in $raw) {
            if ($line -match '^\s*(?:Name|名称)\s*:\s*(.+?)\s*$') {
                $sawInterfaceName = $true
                $inTargetInterface = (-not $InterfaceName) -or ($Matches[1].Trim() -eq $InterfaceName)
                continue
            }

            if ((-not $sawInterfaceName -or $inTargetInterface) -and
                $line -match '^\s*SSID\s*:\s*(.+?)\s*$' -and
                $line -notmatch '^\s*BSSID\s*:') {
                $ssid = $Matches[1].Trim()
                if ($ssid -and $ssid -ne 'N/A') {
                    return $ssid
                }
            }
        }
    }
    catch {
    }

    return ''
}

function Get-WifiSnapshotOnce {
    $adapter = Get-NetAdapter -ErrorAction SilentlyContinue |
        Where-Object {
            $_.InterfaceDescription -match 'Wi-?Fi|Wireless|802\.11' -or
            $_.Name -match '^WLAN$|Wi-?Fi|无线'
        } |
        Sort-Object ifIndex |
        Select-Object -First 1

    if (-not $adapter) {
        return $null
    }

    $profile = Get-NetConnectionProfile -InterfaceAlias $adapter.Name -ErrorAction SilentlyContinue
    $wifiSsid = Get-ConnectedWifiSsid -InterfaceName $adapter.Name
    $ipv4 = Get-NetIPAddress -InterfaceAlias $adapter.Name -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object { $_.IPAddress -and $_.IPAddress -notmatch '^169\.254\.' } |
        Select-Object -First 1 -ExpandProperty IPAddress
    $gatewayIp = Get-InterfaceDefaultGateway -InterfaceIndex ([int]$adapter.ifIndex)

    [pscustomobject]@{
        InterfaceName      = $adapter.Name
        InterfaceIndex     = [int]$adapter.ifIndex
        State              = [string]$adapter.Status
        Ssid               = $wifiSsid
        NetworkProfileName = if ($profile) { [string]$profile.Name } else { '' }
        Mac                = (($adapter.MacAddress -replace '[:-]', '').ToLowerInvariant())
        IPv4               = $ipv4
        Gateway            = $gatewayIp
    }
}

function Read-WifiContextOnce {
    $snapshot = Get-WifiSnapshotOnce
    if (-not $snapshot) {
        return $null
    }

    if ($snapshot.State -ne 'Up') {
        return $null
    }

    if (-not $snapshot.IPv4) {
        return $null
    }

    return $snapshot
}

function Get-WifiContext {
    for ($attempt = 1; $attempt -le 5; $attempt++) {
        $context = Read-WifiContextOnce
        if ($context) {
            return $context
        }

        if ($attempt -lt 5) {
            Start-Sleep -Seconds 2
        }
    }

    return $null
}

function Test-TargetWifiVisible {
    param([string]$Ssid)

    if (-not $Ssid) {
        return $false
    }

    try {
        $raw = & netsh.exe wlan show networks mode=bssid 2>&1
        foreach ($line in $raw) {
            if ($line -match '^\s*SSID\s+\d+\s*:\s*(.+?)\s*$' -and $Matches[1].Trim() -eq $Ssid) {
                return $true
            }
        }
    }
    catch {
        Write-Log -Level 'WARN' -Message ("Wi-Fi scan failed: {0}" -f $_.Exception.Message)
    }

    return $false
}

function Repair-LightNetwork {
    param(
        [string]$InterfaceName,
        [string]$ProfileName = ''
    )

    try {
        & ipconfig.exe /flushdns | Out-Null
        Write-Log -Message 'Flushed local DNS cache.'
    }
    catch {
        Write-Log -Level 'WARN' -Message ("DNS cache flush failed: {0}" -f $_.Exception.Message)
    }

    if ($InterfaceName) {
        try {
            $renewJob = Start-Job -ScriptBlock {
                param([string]$Name)
                & ipconfig.exe /renew $Name | Out-Null
            } -ArgumentList $InterfaceName

            try {
                if (-not (Wait-Job -Job $renewJob -Timeout 20)) {
                    Stop-Job -Job $renewJob -Force -ErrorAction SilentlyContinue
                    throw "DHCP renew timed out after 20 seconds."
                }

                Receive-Job -Job $renewJob | Out-Null
            }
            finally {
                Remove-Job -Job $renewJob -Force -ErrorAction SilentlyContinue
            }

            Write-Log -Message ("Requested DHCP renew for interface '{0}'." -f $InterfaceName)
        }
        catch {
            Write-Log -Level 'WARN' -Message ("DHCP renew failed: {0}" -f $_.Exception.Message)
        }

        if ($ProfileName -and -not (Read-WifiContextOnce)) {
            try {
                Write-Log -Message ("Reconnecting Wi-Fi profile '{0}' to request a fresh DHCP lease." -f $ProfileName)
                & netsh.exe wlan disconnect interface="$InterfaceName" 2>&1 | Out-Null
                Start-Sleep -Seconds 3
                $reconnectOutput = & netsh.exe wlan connect name="$ProfileName" interface="$InterfaceName" 2>&1 | Out-String
                $reconnectOutput = $reconnectOutput.Trim()
                if ($reconnectOutput) {
                    Write-Log -Message $reconnectOutput
                }
            }
            catch {
                Write-Log -Level 'WARN' -Message ("Wi-Fi reconnect after DHCP failure failed: {0}" -f $_.Exception.Message)
            }
        }
    }
}

function Connect-TargetWifi {
    param([psobject]$Config)

    $profileName = if ($Config.PSObject.Properties.Name -contains 'profileName' -and $Config.profileName) {
        [string]$Config.profileName
    }
    else {
        [string]$Config.ssid
    }

    $snapshot = Get-WifiSnapshotOnce
    $interfaceName = if ($snapshot) { $snapshot.InterfaceName } else { '' }

    if ($snapshot -and $snapshot.Ssid -eq $Config.ssid) {
        Write-Log -Message ("Already associated with Wi-Fi '{0}', waiting for IP address..." -f $Config.ssid)
    }
    else {
        Write-Log -Message ("Attempting to connect to Wi-Fi profile '{0}'." -f $profileName)
        if ($interfaceName) {
            $connectOutput = & netsh.exe wlan connect name="$profileName" interface="$interfaceName" 2>&1 | Out-String
        }
        else {
            $connectOutput = & netsh.exe wlan connect name="$profileName" 2>&1 | Out-String
        }

        $connectOutput = $connectOutput.Trim()
        if ($connectOutput) {
            Write-Log -Message $connectOutput
        }
        Write-Log -Message ("Waiting for Wi-Fi context on '{0}'." -f $Config.ssid)
    }

    for ($attempt = 1; $attempt -le 20; $attempt++) {
        Start-Sleep -Seconds 2
        $context = Read-WifiContextOnce
        if ($context -and $context.Ssid -eq $Config.ssid) {
            return $context
        }
    }

    $latest = Get-WifiSnapshotOnce
    if (-not $context -and $latest) {
        Write-Log -Level 'WARN' -Message ("Wi-Fi did not become ready as '{0}' after waiting. Latest state: '{1}', SSID: '{2}', network profile: '{3}', IPv4: '{4}'." -f $Config.ssid, $latest.State, $latest.Ssid, $latest.NetworkProfileName, $latest.IPv4)
    }

    Repair-LightNetwork -InterfaceName $interfaceName -ProfileName $profileName
    return Get-WifiContext -Attempts 15 -DelaySeconds 2
}

function Invoke-DirectHttpGet {
    param(
        [string]$Url,
        [string]$InterfaceIp
    )

    $curl = Get-Command curl.exe -ErrorAction SilentlyContinue
    if ($curl) {
        $args = @(
            '--noproxy', '*',
            '--ipv4',
            '--silent',
            '--show-error',
            '--max-time', '5'
        )

        if ($InterfaceIp) {
            $args += @('--interface', $InterfaceIp)
        }

        $args += $Url
        $raw = Invoke-CurlDirect -Arguments $args
        return ($raw | Out-String).Trim()
    }
    else {
        $client = New-Object System.Net.WebClient
        $client.Proxy = $null
        $client.Encoding = [Text.Encoding]::UTF8
        return $client.DownloadString($Url).Trim()
    }
}

function Invoke-DirectJsonp {
    param(
        [string]$Url,
        [string]$InterfaceIp
    )

    $curl = Get-Command curl.exe -ErrorAction SilentlyContinue
    if ($curl) {
        $args = @(
            '--noproxy', '*',
            '--ipv4',
            '--silent',
            '--show-error',
            '--max-time', '20'
        )

        if ($InterfaceIp) {
            $args += @('--interface', $InterfaceIp)
        }

        $args += $Url
        $raw = Invoke-CurlDirect -Arguments $args
        $text = ($raw | Out-String).Trim()
    }
    else {
        $client = New-Object System.Net.WebClient
        $client.Proxy = $null
        $client.Encoding = [Text.Encoding]::UTF8
        $text = $client.DownloadString($Url).Trim()
    }

    if ($text -match '^[^(]+\((.*)\)\s*$') {
        $text = $Matches[1]
    }

    if ($text -notmatch '^\s*[\{\[]') {
        $preview = if ($text.Length -gt 200) { $text.Substring(0, 200) } else { $text }
        throw "Unexpected response: $preview"
    }

    return $text | ConvertFrom-Json
}

function Build-QueryString {
    param([hashtable]$Parameters)

    return ($Parameters.GetEnumerator() | ForEach-Object {
            '{0}={1}' -f [uri]::EscapeDataString([string]$_.Key), [uri]::EscapeDataString([string]$_.Value)
        }) -join '&'
}

function Get-DrcomStatus {
    param(
        [psobject]$Context,
        [psobject]$Config
    )

    $callback = 'cb{0}' -f [DateTimeOffset]::Now.ToUnixTimeMilliseconds()
    $url = 'http://{0}/drcom/chkstatus?callback={1}' -f $Config.portalHost, $callback
    return Invoke-DirectJsonp -Url $url -InterfaceIp $Context.IPv4
}

function Update-ConfigFromStatus {
    param(
        [psobject]$Config,
        [psobject]$Status
    )

    $uid = Get-PropertySafely -Object $Status -PropertyName 'uid'
    $ac = Get-PropertySafely -Object $Status -PropertyName 'AC'
    $account = @($uid, $ac) | Where-Object { $_ } | Select-Object -First 1
    if ($account -and $account -match '(@[^@]+)$') {
        $Config.lastKnownAccount = $account
        $Config.lastKnownSuffix = $Matches[1]
        $Config.lastSeenAt = (Get-Date).ToString('s')
        Save-Config -Config $Config
    }
}

function Get-LoginSuffix {
    param([psobject]$Config)

    if ($Config.preferLastKnownSuffix -and $Config.lastKnownSuffix) {
        return [string]$Config.lastKnownSuffix
    }

    return [string]$Config.preferredSuffix
}

function Build-LoginAccount {
    param(
        [pscredential]$Credential,
        [psobject]$Config
    )

    if ($Credential.UserName -match '@') {
        return $Credential.UserName
    }

    return '{0}{1}' -f $Credential.UserName, (Get-LoginSuffix -Config $Config)
}

function Test-PortalRedirectUrl {
    param([string]$Url)

    return ($Url -and $Url -match '\?' -and $Url -match '(?i)(wlan|nas|acip|userip|station_ip|switchip|sysname)')
}

function Add-PortalParamFromText {
    param(
        [hashtable]$Params,
        [string]$Text,
        [string]$TargetKey,
        [string[]]$Names
    )

    foreach ($name in $Names) {
        $escapedName = [regex]::Escape($name)
        $patterns = @(
            ('(?i)\b{0}\s*=\s*[''"]([^''"]+)[''"]' -f $escapedName),
            ('(?i)[?&]{0}=([^&#''"\s<>]+)' -f $escapedName)
        )

        foreach ($pattern in $patterns) {
            if ($Text -match $pattern) {
                $value = [uri]::UnescapeDataString($Matches[1])
                if ($value -and $value -notmatch '^(?:0+\.0+\.0+\.0+|000000000000)$') {
                    $Params[$TargetKey] = $value
                    return $true
                }
            }
        }
    }

    return $false
}

function Save-AcParamCache {
    param(
        [psobject]$Config,
        [string]$WlanAcIp,
        [string]$WlanAcName
    )

    $changed = $false
    if ($WlanAcIp) {
        $Config | Add-Member -MemberType NoteProperty -Name 'lastAcIp' -Value $WlanAcIp -Force
        $changed = $true
    }
    if ($WlanAcName) {
        $Config | Add-Member -MemberType NoteProperty -Name 'lastAcName' -Value $WlanAcName -Force
        $changed = $true
    }
    if ($changed) {
        $Config | Add-Member -MemberType NoteProperty -Name 'lastAcSeenAt' -Value (Get-Date).ToString('s') -Force
        Save-Config -Config $Config
    }
}

function Get-PortalRedirectParams {
    param(
        [psobject]$Context,
        [psobject]$Config
    )

    Write-Log -Message "Attempting to auto-detect access server (AC) parameters via redirection..."

    $interfaceIp = [string](Get-PropertySafely -Object $Context -PropertyName 'IPv4' -DefaultValue '')
    $interfaceIndex = [int](Get-PropertySafely -Object $Context -PropertyName 'InterfaceIndex' -DefaultValue 0)
    $gatewayIp = [string](Get-PropertySafely -Object $Context -PropertyName 'Gateway' -DefaultValue '')
    if (-not $gatewayIp -and $interfaceIndex) {
        $gatewayIp = Get-InterfaceDefaultGateway -InterfaceIndex $interfaceIndex
    }

    $probeUrls = @()
    if ($gatewayIp) {
        $probeUrls += "http://$gatewayIp"
    }
    $portalHost = Get-EndpointHost -Endpoint ([string](Get-PropertySafely -Object $Config -PropertyName 'portalHost' -DefaultValue '10.200.253.5'))
    $eportalHost = Get-EndpointHost -Endpoint ([string](Get-PropertySafely -Object $Config -PropertyName 'eportalHost' -DefaultValue '10.200.253.5'))
    foreach ($hostName in @($portalHost, $eportalHost, '10.200.253.5') | Where-Object { $_ } | Select-Object -Unique) {
        $probeUrls += "http://$hostName"
        $probeUrls += "http://$hostName`:801/eportal/"
    }
    $probeUrls += "http://connectivitycheck.gstatic.com/generate_204"
    $probeUrls += "http://1.1.1.1"
    $probeUrls = $probeUrls | Select-Object -Unique

    $redirectUrl = ""
    foreach ($url in $probeUrls) {
        try {
            Write-Log -Message "Probing redirect via: $url"
            $curlRedirArgs = @(
                '--noproxy', '*',
                '--ipv4',
                '--silent',
                '--show-error',
                '--location',
                '--write-out', '%{url_effective}',
                '--max-time', '4',
                '--output', 'NUL'
            )
            if ($interfaceIp) {
                $curlRedirArgs += @('--interface', $interfaceIp)
            }
            $curlRedirArgs += $url
            $candidateRedirect = (Invoke-CurlDirect -Arguments $curlRedirArgs | Out-String).Trim()
            if (Test-PortalRedirectUrl -Url $candidateRedirect) {
                $redirectUrl = $candidateRedirect
                Write-Log -Message "Portal redirect captured: $redirectUrl"
                break
            }
            elseif ($candidateRedirect) {
                Write-Log -Message "Ignoring non-portal redirect: $candidateRedirect"
            }
        }
        catch {
            Write-Log -Level "WARN" -Message "Redirect probe failed for $url : $($_.Exception.Message)"
        }
    }

    $params = @{}
    if ($redirectUrl -and $redirectUrl -match '\?') {
        Write-Log -Message "Parsing redirect URL parameters..."
        $queryString = ($redirectUrl -split '\?', 2)[1]
        foreach ($part in $queryString.Split('&')) {
            $kv = $part -split '=', 2
            if ($kv.Length -eq 2) {
                $key = [uri]::UnescapeDataString($kv[0]).ToLowerInvariant()
                $value = [uri]::UnescapeDataString($kv[1])
                $params[$key] = $value
            }
        }
        Write-Log -Message ("Extracted {0} params from redirect: {1}" -f $params.Count, ($params.Keys -join ', '))
    }
    else {
        Write-Log -Level "WARN" -Message "Could not capture redirect URL. Probing portal HTML..."
        try {
            $htmlUrl = if ($portalHost) { "http://$portalHost/" } else { 'http://10.200.253.5/' }
            $html = Invoke-DirectHttpGet -Url $htmlUrl -InterfaceIp $interfaceIp

            [void](Add-PortalParamFromText -Params $params -Text $html -TargetKey 'wlan_ac_ip' -Names @('wlanacip', 'v46acip', 'acip', 'switchip', 'nasip', 'nas-ip'))
            [void](Add-PortalParamFromText -Params $params -Text $html -TargetKey 'wlan_ac_name' -Names @('wlanacname', 'v46acname', 'sysname', 'nasname', 'nas-name'))
            [void](Add-PortalParamFromText -Params $params -Text $html -TargetKey 'wlan_user_ip' -Names @('wlanuserip', 'userip', 'user-ip', 'UserIP', 'uip', 'station_ip', 'v46ip', 'v4ip', 'ss5'))
            [void](Add-PortalParamFromText -Params $params -Text $html -TargetKey 'wlan_user_mac' -Names @('wlanusermac', 'usermac', 'umac', 'client_mac', 'station_mac', 'mac', 'ss4', 'olmac'))

            if (-not $params.ContainsKey('wlan_ac_ip')) {
                $ipMatches = [regex]::Matches($html, '\b(10\.\d{1,3}\.\d{1,3}\.\d{1,3})\b')
                if ($ipMatches.Count -gt 0) {
                    foreach ($m in $ipMatches) {
                        $candidate = $m.Groups[1].Value
                        if ($candidate -ne $interfaceIp -and $candidate -ne $portalHost -and $candidate -ne $eportalHost) {
                            $params['wlan_ac_ip'] = $candidate
                            Write-Log -Message "Fallback wlan_ac_ip extracted from HTML: $candidate"
                            break
                        }
                    }
                }
            }

            if ($params.Count -gt 0) {
                Write-Log -Message ("Captured {0} params from portal HTML: {1}" -f $params.Count, ($params.Keys -join ', '))
            } else {
                Write-Log -Level "WARN" -Message "Could not capture parameters from HTML either."
            }
        } catch {
            Write-Log -Level "WARN" -Message "Failed to probe HTML: $($_.Exception.Message)"
        }
    }

    if (-not $params.ContainsKey('wlan_ac_ip') -and -not $params.ContainsKey('wlanacip')) {
        if ($eportalHost) {
            $params['wlan_ac_ip'] = $eportalHost
            Write-Log -Message "Fallback wlan_ac_ip from eportalHost config: $eportalHost"
        }
        elseif ($gatewayIp) {
            $params['wlan_ac_ip'] = $gatewayIp
            Write-Log -Message "Fallback wlan_ac_ip from Wi-Fi gateway: $gatewayIp"
        }
    }

    return $params
}

function Invoke-PortalLogin {
    param(
        [psobject]$Context,
        [psobject]$Config,
        [pscredential]$Credential
    )

    $callback = 'cb{0}' -f [DateTimeOffset]::Now.ToUnixTimeMilliseconds()
    $account = Build-LoginAccount -Credential $Credential -Config $Config
    $plainPassword = Get-PlainTextPassword -SecurePassword $Credential.Password

    $acParams = Get-PortalRedirectParams -Context $Context -Config $Config
    $wlanAcIp = ""
    foreach ($key in @('wlanacip', 'wlan_ac_ip', 'nasip', 'nas_ip', 'wlanacaddr')) {
        if ($acParams.ContainsKey($key)) {
            $wlanAcIp = $acParams[$key]
            break
        }
    }

    $wlanAcName = ""
    foreach ($key in @('wlanacname', 'wlan_ac_name', 'nasname', 'nas_name')) {
        if ($acParams.ContainsKey($key)) {
            $wlanAcName = $acParams[$key]
            break
        }
    }

    $wlanUserIp = $Context.IPv4
    foreach ($key in @('wlanuserip', 'wlan_user_ip', 'ip')) {
        if ($acParams.ContainsKey($key)) {
            $wlanUserIp = $acParams[$key]
            break
        }
    }

    $wlanUserMac = $Context.Mac
    foreach ($key in @('wlanusermac', 'wlan_user_mac', 'mac')) {
        if ($acParams.ContainsKey($key)) {
            $wlanUserMac = ($acParams[$key] -replace '[:-]', '').ToLowerInvariant()
            break
        }
    }

    # Load cached parameters if current probe failed
    if (-not $wlanAcIp -and $Config.PSObject.Properties.Name -contains 'lastAcIp') {
        $wlanAcIp = [string]$Config.lastAcIp
        Write-Log -Message "Using cached wlan_ac_ip: $wlanAcIp"
    }
    if (-not $wlanAcName -and $Config.PSObject.Properties.Name -contains 'lastAcName') {
        $wlanAcName = [string]$Config.lastAcName
        Write-Log -Message "Using cached wlan_ac_name: $wlanAcName"
    }

    $queryHashtable = @{
        callback       = $callback
        login_method   = [string]$Config.loginMethod
        user_account   = $account
        user_password  = $plainPassword
        jsVersion      = [string]$Config.jsVersion
    }

    if ($wlanUserIp) { $queryHashtable['wlan_user_ip'] = $wlanUserIp }
    if ($wlanUserMac) { $queryHashtable['wlan_user_mac'] = $wlanUserMac }
    if ($wlanAcIp) { $queryHashtable['wlan_ac_ip'] = $wlanAcIp }
    if ($wlanAcName) { $queryHashtable['wlan_ac_name'] = $wlanAcName }

    $query = Build-QueryString -Parameters $queryHashtable

    $url = 'http://{0}:801/eportal/?c=Portal&a=login&{1}' -f $Config.eportalHost, $query
    $result = Invoke-DirectJsonp -Url $url -InterfaceIp $Context.IPv4

    [pscustomobject]@{
        Account     = $account
        Result      = $result
        WlanAcIp    = $wlanAcIp
        WlanAcName  = $wlanAcName
        WlanUserIp  = $wlanUserIp
        WlanUserMac = $wlanUserMac
    }
}

function Test-IsOnlineResult {
    param([psobject]$Status)

    $result = Get-PropertySafely -Object $Status -PropertyName 'result'
    return ($null -ne $result) -and (([string]$result -eq '1') -or ([string]$result -eq 'ok'))
}

try {
    $script:mainMutexName = 'Local\NufeCampusLoginMainScript'
    $script:mainMutexCreated = $false
    $script:mainMutex = [System.Threading.Mutex]::new($true, $script:mainMutexName, [ref]$script:mainMutexCreated)
    if (-not $script:mainMutexCreated) {
        Write-Log -Level 'WARN' -Message 'Another instance of NufeCampusLogin is already running. Exiting to prevent conflict.'
        exit 0
    }

    $config = Load-Config
    $snapshot = Get-WifiSnapshotOnce

    if (-not $snapshot) {
        Write-Log -Message 'No Wi-Fi adapter was detected for this run.'
        exit 0
    }

    if ($snapshot.State -eq 'Up' -and $snapshot.Ssid -and $snapshot.Ssid -ne $config.ssid -and -not $ForceLogin) {
        Write-Log -Message ("Connected to '{0}', not '{1}'. Background monitor will not switch Wi-Fi." -f $snapshot.Ssid, $config.ssid)
        exit 0
    }

    $context = Get-WifiContext
    if (-not $context) {
        if (Test-TargetWifiVisible -Ssid $config.ssid) {
            Write-Log -Message ("Current Wi-Fi state is '{0}' on SSID '{1}'. Trying to connect to '{2}' first." -f $snapshot.State, $snapshot.Ssid, $config.ssid)
            $context = Connect-TargetWifi -Config $config
        }
        else {
            Write-Log -Message ("Target SSID '{0}' is not visible. Skipping this run." -f $config.ssid)
            exit 0
        }
    }

    if (-not $context) {
        Write-Log -Message ("Could not get a connected '{0}' Wi-Fi context in this run." -f $config.ssid)
        exit 0
    }

    if ($context.Ssid -ne $config.ssid) {
        if (-not $ForceLogin) {
            Write-Log -Message ("Connected to '{0}', not '{1}'. Background monitor will not switch Wi-Fi." -f $context.Ssid, $config.ssid)
            exit 0
        }

        if (-not (Test-TargetWifiVisible -Ssid $config.ssid)) {
            Write-Log -Message ("Target SSID '{0}' is not visible. Cannot switch Wi-Fi." -f $config.ssid)
            exit 0
        }

        Write-Log -Message ("Manual run requested. Switching from '{0}' to '{1}'." -f $context.Ssid, $config.ssid)
        $context = Connect-TargetWifi -Config $config
    }

    if (-not $context -or $context.Ssid -ne $config.ssid) {
        Write-Log -Message ("Could not switch to '{0}' in this run." -f $config.ssid)
        exit 0
    }

    Initialize-DirectCampusRoutes -Context $context -Config $config

    $status = $null
    try {
        $status = Get-DrcomStatus -Context $context -Config $config
    }
    catch {
        Write-Log -Level 'WARN' -Message ("Status check failed: {0}" -f $_.Exception.Message)
        Repair-LightNetwork -InterfaceName $context.InterfaceName
    }

    $isAlreadyOnline = Test-IsOnlineResult -Status $status
    if ($isAlreadyOnline) {
        Update-ConfigFromStatus -Config $config -Status $status
        $uid = Get-PropertySafely -Object $status -PropertyName 'uid'
        $ac = Get-PropertySafely -Object $status -PropertyName 'AC'
        $account = @($uid, $ac) | Where-Object { $_ } | Select-Object -First 1

        if (-not $ForceLogin) {
            Write-Log -Message ("Already online on '{0}' as '{1}'." -f $context.Ssid, $account)
            exit 0
        }

        $hasCachedAcIp = ($config.PSObject.Properties.Name -contains 'lastAcIp') -and $config.lastAcIp
        $hasCachedAcName = ($config.PSObject.Properties.Name -contains 'lastAcName') -and $config.lastAcName
        if (-not ($hasCachedAcIp -and $hasCachedAcName)) {
            Write-Log -Message ("Already online on '{0}' as '{1}'. Force login skipped because the portal does not expose AC name while already online." -f $context.Ssid, $account)
            exit 0
        }
    }

    $credential = Load-Credential
    $loginAttempt = Invoke-PortalLogin -Context $context -Config $config -Credential $credential
    $loginResult = $loginAttempt.Result

    $resVal = Get-PropertySafely -Object $loginResult -PropertyName 'result'
    if (([string]$resVal -ne '1') -and ([string]$resVal -ne 'ok')) {
        $msgVal = Get-PropertySafely -Object $loginResult -PropertyName 'msg'
        $messageVal = Get-PropertySafely -Object $loginResult -PropertyName 'message'
        $message = @($msgVal, $messageVal) | Where-Object { $_ } | Select-Object -First 1
        if (-not $message) {
            $message = 'Unknown login failure'
        }
        throw "Portal login failed for '$($loginAttempt.Account)': $message"
    }

    Save-AcParamCache -Config $config -WlanAcIp $loginAttempt.WlanAcIp -WlanAcName $loginAttempt.WlanAcName

    Start-Sleep -Seconds 1
    $statusAfter = Get-DrcomStatus -Context $context -Config $config
    if (Test-IsOnlineResult -Status $statusAfter) {
        Update-ConfigFromStatus -Config $config -Status $statusAfter
        $uidAfter = Get-PropertySafely -Object $statusAfter -PropertyName 'uid'
        $acAfter = Get-PropertySafely -Object $statusAfter -PropertyName 'AC'
        $account = @($uidAfter, $acAfter) | Where-Object { $_ } | Select-Object -First 1
        Write-Log -Message ("Portal login succeeded on '{0}' as '{1}'." -f $context.Ssid, $account)

        exit 0
    }

    Write-Log -Level 'WARN' -Message 'Portal login reported success, but the follow-up status check was inconclusive.'
    exit 0
}
catch {
    $errMessage = if ($_.Exception) { $_.Exception.Message } else { $_.ToString() }
    Write-Log -Level 'ERROR' -Message $errMessage
    exit 1
}
finally {
    if ($script:mainMutexCreated -and $script:mainMutex) {
        $script:mainMutex.ReleaseMutex() | Out-Null
        $script:mainMutex.Dispose()
    }
}
