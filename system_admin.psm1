#ClientPC initiates PSRemote session to WinServer
function connect-to-computer{
	param(
		[string]$ServerIP
    )
    if([string]::IsNullOrWhiteSpace($ServerIP)){
    $ServerIP = Read-Host "Enter the Server IP address (e.g., 192.168.115.165)"
    }
	Write-Host "Starting local WinRM service"
	Enable-PSRemoting -Force -SkipNetworkProfileCheck | Out-Null
	Start-Service WinRM -ErrorAction SilentlyContinue

	Set-Item WSMan:\localhost\Client\TrustedHosts -Value $ServerIP -Force
	Set-NetFirewallProfile -Profile Domain,Public,Private -Enabled False

	Write-Host "=== CONNECTING TO SERVER ===" -ForegroundColor Cyan

	$cred = Get-Credential -Message "Enter the Server Administrator credentials ($ServerIP)"
	$session = New-PSSession -ComputerName $ServerIP -Credential $cred

	Enter-PSSession -Session $session
	
}

Export-ModuleMember -Function @('connect-to-computer')


$logDir  = "C:\Logs"
$logFile = Join-Path -Path $logDir -ChildPath "logs.txt"

# Create directory and log file if they don't exist
if (-not (Test-Path -Path $logDir)) {
    New-Item -Path $logDir -ItemType Directory -Force | Out-Null
}
if (-not (Test-Path -Path $logFile)) {
    New-Item -Path $logFile -ItemType File -Force | Out-Null
}
function Write-ServerLog {
    [CmdletBinding()]
    param (
        # Description of the task or script activity being recorded
        [Parameter(Mandatory = $true)]
        [string]$Task,

        # Target log file path on the server
        [string]$LogPath = "C:\Logs\logs.txt"
    )

    # Ensure the parent directory exists before writing
    $parentDir = Split-Path -Path $LogPath -Parent
    if (-not [string]::IsNullOrWhiteSpace($parentDir) -and -not (Test-Path -Path $parentDir)) {
        New-Item -Path $parentDir -ItemType Directory -Force | Out-Null
    }

    # Format entry as "YYYY-MM-DD HH:mm:ss - <Task>" and append in UTF-8
    $timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    $entry = "$timestamp - $Task"
    Add-Content -Path $LogPath -Value $entry -Encoding UTF8
}

function Test-ServerConnectionAndLog {
    [CmdletBinding()]
    param (
        # Log message recorded to verify logging works
        [string]$TaskMessage = "Verified connection and server logging",

        # Target log file path on the server
        [string]$LogPath = "C:\Logs\logs.txt"
    )

    # Confirm scripts are executing on the server and show host details
    $serverInfo = [PSCustomObject]@{
        ServerName = $env:COMPUTERNAME
        IPv4       = (Get-NetIPAddress -AddressFamily IPv4 | Where-Object { $_.InterfaceAlias -notlike "*Loopback*" } | Select-Object -First 1).IPAddress
        LogPath    = $LogPath
    }

    # Ensure Write-ServerLog is available in this scope
    if (-not (Get-Command -Name Write-ServerLog -ErrorAction SilentlyContinue)) {
        function Write-ServerLog {
            [CmdletBinding()]
            param (
                [Parameter(Mandatory = $true)]
                [string]$Task,
                [string]$Path = "C:\Logs\logs.txt"
            )
            $dir = Split-Path -Path $Path -Parent
            if (-not [string]::IsNullOrWhiteSpace($dir) -and -not (Test-Path -Path $dir)) {
                New-Item -Path $dir -ItemType Directory -Force | Out-Null
            }
            $entry = "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') - $Task"
            Add-Content -Path $Path -Value $entry -Encoding UTF8
        }
    }

    # Write the test entry and read back the last line to confirm
    Write-ServerLog -Task $TaskMessage -LogPath $LogPath
    $latestEntry = Get-Content -Path $LogPath -Tail 1

    [PSCustomObject]@{
        ConnectedServer = $serverInfo.ServerName
        ServerIP        = $serverInfo.IPv4
        LogFile         = $serverInfo.LogPath
        LatestLogEntry  = $latestEntry
        Status          = "OK"
    }
}
Test-ServerConnectionAndLog

function Promote-ToDomainController {
    param (
        [string]$ServerIP = "192.168.20.3",
        [string]$DomainName = "JYmicksandmacks.local",
        [string]$Password = "Password1",
        [string]$LogPath = "C:\Logs\logs.txt"
    )

    $cred = Get-Credential -Message "Enter Administrator credentials for $ServerIP"
    $safePass = ConvertTo-SecureString $Password -AsPlainText -Force

    Invoke-Command -ComputerName $ServerIP -Credential $cred -ScriptBlock {
        param ($TargetDomain, $DsrmPass, $LogFile)

        if (Get-Command -Name Write-ServerLog -ErrorAction SilentlyContinue) {
            Write-ServerLog -Task "Promote Server to Domain Controller ($TargetDomain)" -LogPath $LogFile
        }

        Install-WindowsFeature -Name AD-Domain-Services -IncludeManagementTools | Out-Null
        Import-Module -Name ADDSDeployment
        Install-ADDSForest `
            -DomainName $TargetDomain `
            -SafeModeAdministratorPassword $DsrmPass `
            -Force
    } -ArgumentList $DomainName, $safePass, $LogPath
}

Promote-ToDomainController


function Connect-DomainPC {
    param (
        [string]$ServerIP = "192.168.20.3",
        [string]$DomainName = "JYmicksandmacks.local",
        [string]$InterfaceAlias = "Ethernet0",
        [string]$LogPath = "C:\Logs\logs.txt",
        [switch]$JoinDomain
    )

    if ($JoinDomain) {
        # 1. Point Ethernet0 DNS to the Domain Controller (Server at 192.168.20.3)
        Set-DnsClientServerAddress -InterfaceAlias $InterfaceAlias -ServerAddresses $ServerIP
        Get-DnsClientServerAddress -AddressFamily IPv4

        # 2. Join the client to JYmicksandmacks.local and reboot
        Add-Computer -DomainName $DomainName -Credential (Get-Credential) -Restart
        return
    }

    $cred = Get-Credential -Message "Enter domain credentials for $ServerIP"
    $session = New-PSSession -ComputerName $ServerIP -Credential $cred

    if ($ServerIP -eq "192.168.20.3") {
        Invoke-Command -Session $session -ScriptBlock {
            param ($File)
            if (Get-Command Write-ServerLog -ErrorAction SilentlyContinue) {
                Write-ServerLog -Task "Connect PowerShell session from domain client" -LogPath $File
            }
        } -ArgumentList $LogPath
    }

    Enter-PSSession -Session $session
}

function Add-ADOUFromCsv {
    param (
        [string]$CsvPath = "C:\myscript\ou.csv",
        [string]$ServerIP = "192.168.20.3",
        [string]$DefaultPath = "DC=JYmicksandmacks,DC=local",
        [string]$LogPath = "C:\Logs\logs.txt"
    )

    if (-not (Test-Path -Path $CsvPath)) {
        Write-Warning "CSV file not found on client: $CsvPath"
        return
    }

    $ous = Import-Csv -Path $CsvPath
    $cred = Get-Credential -Message "Enter domain admin credentials for $ServerIP"

    Invoke-Command -ComputerName $ServerIP -Credential $cred -ScriptBlock {
        param ($OuList, $FallbackPath, $LogFile)

        Import-Module ActiveDirectory -ErrorAction Stop

        if (Get-Command -Name Write-ServerLog -ErrorAction SilentlyContinue) {
            Write-ServerLog -Task "Add Organizational Units from local client CSV" -LogPath $LogFile
        }

        foreach ($row in $OuList) {
            $ouName = $row.OUName.Trim()
            $targetPath = if (-not [string]::IsNullOrWhiteSpace($row.Path)) { $row.Path.Trim() } else { $FallbackPath }

            if ([string]::IsNullOrWhiteSpace($ouName)) { continue }

            $dn = "OU=$ouName,$targetPath"
            $exists = $false

            try {
                $null = Get-ADOrganizationalUnit -Identity $dn -ErrorAction Stop
                $exists = $true
            }
            catch [Microsoft.ActiveDirectory.Management.ADIdentityNotFoundException] {
                $exists = $false
            }

            if ($exists) {
                Write-Output "OU already exists: $dn"
            }
            else {
                New-ADOrganizationalUnit -Name $ouName -Path $targetPath -ProtectedFromAccidentalDeletion $false
                Write-Output "Created OU: $dn"
            }
        }
    } -ArgumentList $ous, $DefaultPath, $LogPath
}

Add-ADOUFromCsv

function Add-ADUserFromCsv {
    param (
        [string]$CsvPath = "C:\myscript\users.csv",
        [string]$ServerIP = "192.168.20.3",
        [string]$DomainBase = "DC=JYmicksandmacks,DC=local",
        [string]$DomainSuffix = "JYmicksandmacks.local",
        [string]$LogPath = "C:\Logs\logs.txt"
    )

    if (-not (Test-Path -Path $CsvPath)) {
        Write-Warning "CSV file not found on client: $CsvPath"
        return
    }

    $users = Import-Csv -Path $CsvPath
    $cred = Get-Credential -Message "Enter domain admin credentials for $ServerIP"

    Invoke-Command -ComputerName $ServerIP -Credential $cred -ScriptBlock {
        param ($UserList, $BaseDn, $UpnSuffix, $LogFile)

        Import-Module ActiveDirectory -ErrorAction Stop

        if (Get-Command -Name Write-ServerLog -ErrorAction SilentlyContinue) {
            Write-ServerLog -Task "Add AD users from local client CSV" -LogPath $LogFile
        }

        foreach ($row in $UserList) {
            $name = $row.Name.Trim()
            $sam = $row.SamAccountName.Trim()
            $ouName = $row.OU.Trim()
            $upn = if (-not [string]::IsNullOrWhiteSpace($row.UserPrincipalName)) {
                $row.UserPrincipalName.Trim()
            }
            else {
                "$sam@$UpnSuffix"
            }
            $plainPassword = $row.Password.Trim()

            if ([string]::IsNullOrWhiteSpace($sam) -or [string]::IsNullOrWhiteSpace($ouName)) {
                Write-Warning "Skipping row with missing SamAccountName or OU: $name"
                continue
            }

            $ouPath = "OU=$ouName,$BaseDn"

            try {
                $null = Get-ADOrganizationalUnit -Identity $ouPath -ErrorAction Stop
            }
            catch {
                Write-Warning "Target OU not found: $ouPath (skipping user $sam)"
                continue
            }

            $existingUser = Get-ADUser -Filter "SamAccountName -eq '$sam'" -ErrorAction SilentlyContinue
            if ($existingUser) {
                Write-Output "User already exists: $sam"
                continue
            }

            $securePass = ConvertTo-SecureString -String $plainPassword -AsPlainText -Force

            New-ADUser `
                -Name $name `
                -SamAccountName $sam `
                -UserPrincipalName $upn `
                -Path $ouPath `
                -AccountPassword $securePass `
                -Enabled $true `
                -ChangePasswordAtLogon $false

            Write-Output "Created user '$sam' in $ouPath"
        }
    } -ArgumentList $users, $DomainBase, $DomainSuffix, $LogPath
}

Add-ADUserFromCsv

function Add-ComputerToDomainFromServer {
    param (
        [Parameter(Mandatory = $true)]
        [string]$TargetComputer,
        [string]$DomainName = "JYmicksandmacks.local",
        [string]$LogPath = "C:\Logs\logs.txt"
    )

    Import-Module ActiveDirectory -ErrorAction Stop

    # 1. Verify the target computer is contactable from the Server
    if (-not (Test-Connection -ComputerName $TargetComputer -Count 2 -Quiet)) {
        Write-Warning "Cannot contact '$TargetComputer' from the server. Check IP/hostname, network, and firewall."
        return
    }

    # 2. Prompt for administrator credentials
    $cred = Get-Credential -Message "Enter domain/local administrator credentials to join $TargetComputer to $DomainName"

    # 3. Join the target computer to the domain and restart it
    try {
        Add-Computer -ComputerName $TargetComputer -DomainName $DomainName -Credential $cred -Restart -Force -ErrorAction Stop
        Write-Output "Join command sent for '$TargetComputer' to '$DomainName'. Computer will restart."

        if (Get-Command -Name Write-ServerLog -ErrorAction SilentlyContinue) {
            Write-ServerLog -Task "Joined $TargetComputer to $DomainName from server" -LogPath $LogPath
        }
    }
    catch {
        Write-Warning "Failed to join '$TargetComputer' to '$DomainName': $_"
    }
}


function Set-LabDhcpScope {
    param (
        [string]$ScopeName = "Lab_10_1_1_0",
        [string]$StartRange = "10.1.1.100",
        [string]$EndRange = "10.1.1.200",
        [string]$SubnetMask = "255.255.255.0",
        [string]$RouterIP = "10.1.1.1",
        [string]$DnsServer = "10.1.1.2",
        [string]$DnsDomain = "w2k22ad.local",
        [string]$LogPath = "C:\Logs\logs.txt"
    )

    if (-not (Get-WindowsFeature -Name DHCP).Installed) {
        Install-WindowsFeature -Name DHCP -IncludeManagementTools | Out-Null
    }
    Import-Module DhcpServer -ErrorAction Stop

    Write-Output "Checking existing IPv4 DHCP scopes..."
    $existingScopes = Get-DhcpServerv4Scope -ErrorAction SilentlyContinue

    if ($existingScopes) {
        Write-Output "Existing DHCP scopes found:"
        $existingScopes | Select-Object ScopeId, Name, StartRange, EndRange, SubnetMask, State | Format-Table -AutoSize
    }
    else {
        Write-Output "No existing IPv4 DHCP scopes found."
    }

    $targetScope = Get-DhcpServerv4Scope -ScopeId "10.1.1.0" -ErrorAction SilentlyContinue
    if (-not $targetScope) {
        Add-DhcpServerv4Scope `
            -Name $ScopeName `
            -StartRange $StartRange `
            -EndRange $EndRange `
            -SubnetMask $SubnetMask `
            -State Active

        Write-Output "Created and activated DHCP scope 10.1.1.0/24 ($StartRange - $EndRange)."
    }
    else {
        Write-Output "Scope 10.1.1.0 already exists."
    }

    Set-DhcpServerv4OptionValue -ScopeId "10.1.1.0" -Router $RouterIP -DnsServer $DnsServer -DnsDomain $DnsDomain -Force

    try {
        Add-DhcpServerInDC -ErrorAction SilentlyContinue
    }
    catch {
    }

    Get-DhcpServerv4Scope -ScopeId "10.1.1.0" | Select-Object ScopeId, Name, StartRange, EndRange, SubnetMask, State

    if (Get-Command -Name Write-ServerLog -ErrorAction SilentlyContinue) {
        Write-ServerLog -Task "Configured DHCP scope 10.1.1.0/24" -LogPath $LogPath
    }
}


function Get-TopTenSystemErrors {
    param (
        [string]$ComputerName = $env:COMPUTERNAME,
        [string]$OutputPath = "C:\myLogs\toptenerrors.txt",
        [string]$LogPath = "C:\Logs\logs.txt"
    )

    # Ensure output directory exists
    $outputDir = Split-Path -Path $OutputPath -Parent
    if (-not (Test-Path -Path $outputDir)) {
        New-Item -Path $outputDir -ItemType Directory -Force | Out-Null
    }

    try {
        $errors = Get-WinEvent -ComputerName $ComputerName -FilterHashtable @{
            LogName = 'System'
            Level   = 2   # 1 = Critical, 2 = Error, 3 = Warning, 4 = Information
        } -MaxEvents 10 -ErrorAction Stop |
            Select-Object TimeCreated, Id, ProviderName, LevelDisplayName, Message

        $errors | Out-File -FilePath $OutputPath -Encoding UTF8 -Width 200

        if (Get-Command -Name Write-ServerLog -ErrorAction SilentlyContinue) {
            Write-ServerLog -Task "Exported top 10 System errors from $ComputerName to $OutputPath" -LogPath $LogPath
        }

        Write-Output "Top 10 System errors from '$ComputerName' saved to '$OutputPath'."
        return $errors
    }
    catch {
        Write-Warning "Failed to retrieve System errors from '$ComputerName': $_"
    }
}

function Register-DailyDiskCleanup {
    param (
        [string]$ComputerName = "localhost",
        [string]$TaskName = "DailyDiskCleanup6AM",
        [string]$LogPath = "C:\Logs\logs.txt"
    )

    $isLocal = ($ComputerName -eq "localhost") -or
               ($ComputerName -eq "127.0.0.1") -or
               ($ComputerName -eq $env:COMPUTERNAME)

    $taskScriptBlock = {
        param ($Name)

        # Clean temporary files and Recycle Bin for daily automated maintenance
        $actionScript = {
            Remove-Item -Path "$env:windir\Temp\*" -Recurse -Force -ErrorAction SilentlyContinue
            Remove-Item -Path "$env:TEMP\*" -Recurse -Force -ErrorAction SilentlyContinue
            Clear-RecycleBin -Force -ErrorAction SilentlyContinue
        }

        $encodedCommand = [Convert]::ToBase64String(
            [Text.Encoding]::Unicode.GetBytes($actionScript.ToString())
        )

        $action = New-ScheduledTaskAction `
            -Execute "powershell.exe" `
            -Argument "-NoProfile -WindowStyle Hidden -EncodedCommand $encodedCommand"

        $trigger = New-ScheduledTaskTrigger -Daily -At 6:00AM

        $principal = New-ScheduledTaskPrincipal `
            -UserId "SYSTEM" `
            -LogonType ServiceAccount `
            -RunLevel Highest

        $settings = New-ScheduledTaskSettingsSet `
            -AllowStartIfOnBatteries `
            -DontStopIfGoingOnBatteries `
            -StartWhenAvailable

        Register-ScheduledTask `
            -TaskName $Name `
            -Action $action `
            -Trigger $trigger `
            -Principal $principal `
            -Settings $settings `
            -Force | Out-Null

        Get-ScheduledTask -TaskName $Name | Select-Object TaskName, State
    }

    try {
        if ($isLocal) {
            $result = & $taskScriptBlock -Name $TaskName
        }
        else {
            $result = Invoke-Command -ComputerName $ComputerName -ScriptBlock $taskScriptBlock -ArgumentList $TaskName -ErrorAction Stop
        }

        if (Get-Command -Name Write-ServerLog -ErrorAction SilentlyContinue) {
            Write-ServerLog -Task "Registered daily 6 AM disk cleanup task '$TaskName' on $ComputerName" -LogPath $LogPath
        }

        Write-Output "Scheduled task '$TaskName' configured to run daily at 06:00 on '$ComputerName':"
        $result
    }
    catch {
        Write-Warning "Failed to register scheduled task '$TaskName' on '$ComputerName': $_"
    }
}


# 1. Create folder and SMB share if not already present (adjust path if needed)
$sharePath = "C:\Shares\mickandmacks_share"
$shareName = "mickandmacks_share"
$domainFqdn = (Get-ADDomain).DNSRoot

if (-not (Test-Path -Path $sharePath)) {
    New-Item -Path $sharePath -ItemType Directory -Force | Out-Null
}

if (-not (Get-SmbShare -Name $shareName -ErrorAction SilentlyContinue)) {
    New-SmbShare -Name $shareName -Path $sharePath -FullAccess "Authenticated Users" | Out-Null
}

# 2. Create the logon script in SYSVOL so all DCs host it
$sysvolScripts = "\\$domainFqdn\SYSVOL\$domainFqdn\scripts"
if (-not (Test-Path -Path $sysvolScripts)) {
    New-Item -Path $sysvolScripts -ItemType Directory -Force | Out-Null
}

$scriptFile = Join-Path -Path $sysvolScripts -ChildPath "Map-MicksAndMacksDrive.ps1"

@'
$DriveLetter = "S"
$UncPath     = "\\server1.w2k22ad.local\mickandmacks_share"

# Remove existing S: mapping if already present so it reconnects cleanly
if (Get-PSDrive -Name $DriveLetter -ErrorAction SilentlyContinue) {
    Remove-PSDrive -Name $DriveLetter -Force -ErrorAction SilentlyContinue
}

if (Get-SmbMapping -LocalPath "${DriveLetter}:" -ErrorAction SilentlyContinue) {
    net use "${DriveLetter}:" /delete /yes | Out-Null
}

New-PSDrive -Name $DriveLetter -PSProvider FileSystem -Root $UncPath -Persist -Scope Global -ErrorAction Stop | Out-Null
'@ | Set-Content -Path $scriptFile -Encoding UTF8

Get-Content -Path $scriptFile

Import-Module GroupPolicy, ActiveDirectory -ErrorAction Stop

$gpoName = "Map MicksAndMacks Share (S:)"
$domainDn = (Get-ADDomain).DistinguishedName
$domainFqdn = (Get-ADDomain).DNSRoot

# Create GPO if it does not exist
$gpo = Get-GPO -Name $gpoName -ErrorAction SilentlyContinue
if (-not $gpo) {
    $gpo = New-GPO -Name $gpoName
}

# Link GPO to the domain root (or target a specific OU instead)
if (-not ($gpo | Get-GPOInheritance -Target $domainDn -ErrorAction SilentlyContinue)) {
    New-GPLink -Name $gpoName -Target $domainDn -LinkEnabled Yes -ErrorAction SilentlyContinue
}

# Configure User Logon script in GPO registry/scripts extension via GPMC UI or XML/LGPO
Write-Output "GPO '$gpoName' created and linked to '$domainDn'."
Write-Output "Script path in SYSVOL: \\$domainFqdn\SYSVOL\$domainFqdn\scripts\Map-MicksAndMacksDrive.ps1"