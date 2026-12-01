# Function to write log entries with date/time and task description
function Write-ServerLog {
    [CmdletBinding()]
    param (
        # Description of the task/action being performed
        [Parameter(Mandatory = $true)]
        [string]$Task,

        # Destination log file path
        [string]$LogPath = "C:\Logs\logs.txt"
    )

    # Ensure target directory exists before appending log entry
    $parentDir = Split-Path -Path $LogPath -Parent
    if (-not [string]::IsNullOrWhiteSpace($parentDir) -and -not (Test-Path -Path $parentDir)) {
        New-Item -Path $parentDir -ItemType Directory -Force | Out-Null
    }

    $entry = "{0} - {1}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $Task
    Add-Content -Path $LogPath -Value $entry -Encoding UTF8
}

function Invoke-RemoteServerLog {
    [CmdletBinding()]
    param (
        # Task description to record on the remote server
        [Parameter(Mandatory = $true)]
        [string]$Task,

        # IP address or hostname of the target server
        [Parameter(Mandatory = $true)]
        [string]$ServerIP,

        [PSCredential]$Credential,
        [string]$LogPath = "C:\Logs\logs.txt"
    )

    # Run logging logic directly on the target server
    $invokeParams = @{
        ComputerName = $ServerIP
        ScriptBlock  = {
            param ($TaskMessage, $TargetLog)

            $dir = Split-Path -Path $TargetLog -Parent
            if (-not [string]::IsNullOrWhiteSpace($dir) -and -not (Test-Path -Path $dir)) {
                New-Item -Path $dir -ItemType Directory -Force | Out-Null
            }

            $entry = "{0} - {1}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $TaskMessage
            Add-Content -Path $TargetLog -Value $entry -Encoding UTF8
        }
        ArgumentList = @($Task, $LogPath)
    }

    if ($Credential) {
        $invokeParams.Credential = $Credential
    }

    Invoke-Command @invokeParams
}

# Function to test server connection and verify logging functionality remotely
function Test-ServerConnectionAndLog {
    [CmdletBinding()]
    param (
        [string]$TaskMessage = "Verified server connection and logging",
        [string]$LogPath = "C:\Logs\logs.txt"
    )

    # Retrieve first non-loopback IPv4 address for verification output
    $ipAddress = (Get-NetIPAddress -AddressFamily IPv4 |
        Where-Object { $_.InterfaceAlias -notlike "*Loopback*" } |
        Select-Object -First 1).IPAddress

    Write-ServerLog -Task $TaskMessage -LogPath $LogPath

    $latestEntry = if (Test-Path -Path $LogPath) {
        Get-Content -Path $LogPath -Tail 1
    }
    else {
        $null
    }

    [PSCustomObject]@{
        ServerName     = $env:COMPUTERNAME
        ServerIP       = $ipAddress
        LogFile        = $LogPath
        LatestLogEntry = $latestEntry
        Status         = "OK"
    }
}

# Function to promote Windows Server 2022 to a domain controller remotely
function Promote-ToDomainController {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory = $true)]
        [string]$ServerIP,

        # Target AD forest/domain name (replace XX with your initials as needed)
        [string]$DomainName = "XXmicksandmacks.local",
        [string]$SafeModePassword = "Password1!",
        [string]$LogPath = "C:\Logs\logs.txt"
    )

    # Prompt admin credentials and convert DSRM password to secure string
    $cred = Get-Credential -Message "Enter Administrator credentials for $ServerIP"
    $dsrmSecurePass = ConvertTo-SecureString -String $SafeModePassword -AsPlainText -Force

    # Remotely install AD DS role and promote server as domain controller
    Invoke-Command -ComputerName $ServerIP -Credential $cred -ScriptBlock {
        param ($TargetDomain, $DsrmPass, $TargetLog)

        $dir = Split-Path -Path $TargetLog -Parent
        if (-not [string]::IsNullOrWhiteSpace($dir) -and -not (Test-Path -Path $dir)) {
            New-Item -Path $dir -ItemType Directory -Force | Out-Null
        }
        Add-Content -Path $TargetLog -Value "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') - Promote server to DC ($TargetDomain)" -Encoding UTF8

        # Install AD DS role and promote server to a new domain controller
        Install-WindowsFeature -Name AD-Domain-Services -IncludeManagementTools | Out-Null
        Import-Module -Name ADDSDeployment
        Install-ADDSForest `
            -DomainName $TargetDomain `
            -SafeModeAdministratorPassword $DsrmPass `
            -Force
    } -ArgumentList $DomainName, $dsrmSecurePass, $LogPath
}


# Function to connect a client PC to domain and enable remote PowerShell sessions
function Connect-DomainPC {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory = $true)]
        [string]$TargetComputer,

        [string]$DomainName = "XXmicksandmacks.local",
        [string]$InterfaceAlias = "Ethernet0",
        [string]$LogPath = "C:\Logs\logs.txt",
        [switch]$JoinDomainFirst
    )

    # Point DNS to DC and join client to domain before rebooting
    if ($JoinDomainFirst) {
        Set-DnsClientServerAddress -InterfaceAlias $InterfaceAlias -ServerAddresses $TargetComputer
        $joinCred = Get-Credential -Message "Enter domain credentials to join $DomainName"
        Add-Computer -DomainName $DomainName -Credential $joinCred -Restart
        return
    }

    $cred = Get-Credential -Message "Enter domain credentials for $TargetComputer"
    $session = New-PSSession -ComputerName $TargetComputer -Credential $cred

    # Log connection event on the remote host before entering interactive session
    Invoke-Command -Session $session -ScriptBlock {
        param ($TargetLog, $RemoteHost)
        $dir = Split-Path -Path $TargetLog -Parent
        if (-not [string]::IsNullOrWhiteSpace($dir) -and -not (Test-Path -Path $dir)) {
            New-Item -Path $dir -ItemType Directory -Force | Out-Null
        }
        Add-Content -Path $TargetLog -Value "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') - Connected PS session to $RemoteHost" -Encoding UTF8
    } -ArgumentList $LogPath, $TargetComputer

    Enter-PSSession -Session $session
}

# Function to add Organizational Units (OUs) in Active Directory from a CSV file remotely
function Add-ADOUFromCsv {
    [CmdletBinding()]
    param (
        [string]$CsvPath = "C:\myscript\ou.csv",
        [Parameter(Mandatory = $true)]
        [string]$ServerIP,
        [string]$DomainBase = "DC=XXmicksandmacks,DC=local",
        [string]$LogPath = "C:\Logs\logs.txt"
    )

    if (-not (Test-Path -Path $CsvPath)) {
        Write-Warning "OU CSV file not found: $CsvPath"
        return
    }

    $ouRows = Import-Csv -Path $CsvPath
    if (-not $ouRows) {
        Write-Warning "No OU entries found in $CsvPath"
        return
    }

    $cred = Get-Credential -Message "Enter domain admin credentials for $ServerIP"

    Invoke-Command -ComputerName $ServerIP -Credential $cred -ScriptBlock {
        param ($Ous, $BaseDn, $TargetLog)

        Import-Module ActiveDirectory -ErrorAction Stop
        Add-Content -Path $TargetLog -Value "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') - Add AD OUs from CSV" -Encoding UTF8

        foreach ($row in $Ous) {
            $ouName = [string]$row.OUName
            $ouName = $ouName.Trim()
            if ([string]::IsNullOrWhiteSpace($ouName)) { continue }

            $customPath = [string]$row.Path
            $targetPath = if (-not [string]::IsNullOrWhiteSpace($customPath)) { $customPath.Trim() } else { $BaseDn }
            $dn = "OU=$ouName,$targetPath"

            # Create OU only if it does not already exist
            if (-not (Get-ADOrganizationalUnit -Identity $dn -ErrorAction SilentlyContinue)) {
                New-ADOrganizationalUnit -Name $ouName -Path $targetPath -ProtectedFromAccidentalDeletion $false
                Write-Output "Created OU: $dn"
            }
            else {
                Write-Output "OU already exists: $dn"
            }
        }
    } -ArgumentList $ouRows, $DomainBase, $LogPath
}

# Function to add Active Directory users from CSV file with validation of OU and user existence
function Add-ADUserFromCsv {
    [CmdletBinding()]
    param (
        [string]$CsvPath = "C:\myscript\users.csv",
        [Parameter(Mandatory = $true)]
        [string]$ServerIP,
        [string]$DomainBase = "DC=XXmicksandmacks,DC=local",
        [string]$DomainSuffix = "XXmicksandmacks.local",
        [string]$LogPath = "C:\Logs\logs.txt"
    )

    if (-not (Test-Path -Path $CsvPath)) {
        Write-Warning "User CSV file not found: $CsvPath"
        return
    }

    $userRows = Import-Csv -Path $CsvPath
    if (-not $userRows) {
        Write-Warning "No user entries found in $CsvPath"
        return
    }

    $cred = Get-Credential -Message "Enter domain admin credentials for $ServerIP"

    Invoke-Command -ComputerName $ServerIP -Credential $cred -ScriptBlock {
        param ($Users, $BaseDn, $UpnDomain, $TargetLog)

        Import-Module ActiveDirectory -ErrorAction Stop
        Add-Content -Path $TargetLog -Value "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') - Add AD users from CSV" -Encoding UTF8

        foreach ($row in $Users) {
            $name      = ([string]$row.Name).Trim()
            $sam       = ([string]$row.SamAccountName).Trim()
            $ouName    = ([string]$row.OU).Trim()
            $plainPass = ([string]$row.Password).Trim()

            if ([string]::IsNullOrWhiteSpace($sam) -or [string]::IsNullOrWhiteSpace($ouName)) {
                Write-Warning "Skipping row with missing SamAccountName or OU (Name: '$name')."
                continue
            }

            if ([string]::IsNullOrWhiteSpace($plainPass)) {
                Write-Warning "Skipping user '$sam': missing password."
                continue
            }

            # Verify target OU exists before creating the user
            $ouPath = "OU=$ouName,$BaseDn"
            if (-not (Get-ADOrganizationalUnit -Identity $ouPath -ErrorAction SilentlyContinue)) {
                Write-Warning "Target OU '$ouPath' not found; skipping user '$sam'."
                continue
            }

            # Skip if user account already exists
            if (Get-ADUser -Filter "SamAccountName -eq '$sam'" -ErrorAction SilentlyContinue) {
                Write-Output "User already exists: $sam"
                continue
            }

            $customUpn = ([string]$row.UserPrincipalName).Trim()
            $upn = if (-not [string]::IsNullOrWhiteSpace($customUpn)) { $customUpn } else { "$sam@$UpnDomain" }
            $displayName = if (-not [string]::IsNullOrWhiteSpace($name)) { $name } else { $sam }

            $securePass = ConvertTo-SecureString -String $plainPass -AsPlainText -Force
            New-ADUser `
                -Name $displayName `
                -SamAccountName $sam `
                -UserPrincipalName $upn `
                -Path $ouPath `
                -AccountPassword $securePass `
                -Enabled $true `
                -ChangePasswordAtLogon $false

            Write-Output "Created user '$sam' in $ouPath"
        }
    } -ArgumentList $userRows, $DomainBase, $DomainSuffix, $LogPath
}

# ==============================================================================
# Domain Join from Server: Verify reachability and join target machine to domain
# ==============================================================================
function Add-ComputerToDomainFromServer {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory = $true)]
        [string]$TargetComputer,

        [string]$DomainName = "XXmicksandmacks.local",
        [string]$LogPath = "C:\Logs\logs.txt"
    )

    Import-Module ActiveDirectory -ErrorAction Stop

    # Confirm target computer responds before attempting domain join
    if (-not (Test-Connection -ComputerName $TargetComputer -Count 2 -Quiet)) {
        Write-Warning "Target '$TargetComputer' is not reachable from the server."
        return
    }

    $cred = Get-Credential -Message "Enter administrator credentials to join '$TargetComputer' to '$DomainName'"

    try {
        Add-Computer -ComputerName $TargetComputer -DomainName $DomainName -Credential $cred -Restart -Force -ErrorAction Stop
        Write-ServerLog -Task "Joined '$TargetComputer' to '$DomainName' from server" -LogPath $LogPath
        Write-Output "Domain join initiated for '$TargetComputer' ($DomainName); restarting."
    }
    catch {
        Write-Warning "Failed to join '$TargetComputer' to '$DomainName': $_"
    }
}

# Function to configure DHCP scope on Windows Server with specified parameters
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

    # Install DHCP role if not installed
    if (-not (Get-WindowsFeature -Name DHCP).Installed) {
        Install-WindowsFeature -Name DHCP -IncludeManagementTools | Out-Null
    }
    Import-Module DhcpServer -ErrorAction Stop

    Write-Output "Checking existing IPv4 DHCP scopes..."
    $existingScopes = Get-DhcpServerv4Scope -ErrorAction SilentlyContinue

    # Display existing scopes or state none found
    if ($existingScopes) {
        Write-Output "Existing DHCP scopes found:"
        $existingScopes | Select-Object ScopeId, Name, StartRange, EndRange, SubnetMask, State | Format-Table -AutoSize
    }
    else {
        Write-Output "No existing IPv4 DHCP scopes found."
    }

    # Create scope if does not already exist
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

    # Set DHCP scope option values like router and DNS servers
    Set-DhcpServerv4OptionValue -ScopeId "10.1.1.0" -Router $RouterIP -DnsServer $DnsServer -DnsDomain $DnsDomain -Force

    try {
        Add-DhcpServerInDC -ErrorAction SilentlyContinue
    }
    catch {
    }

    # Show configured scope details
    Get-DhcpServerv4Scope -ScopeId "10.1.1.0" | Select-Object ScopeId, Name, StartRange, EndRange, SubnetMask, State

    # Log the DHCP scope configuration
    if (Get-Command -Name Write-ServerLog -ErrorAction SilentlyContinue) {
        Write-ServerLog -Task "Configured DHCP scope 10.1.1.0/24" -LogPath $LogPath
    }
}

# Function to retrieve and log the top 10 system error events on a computer
function Get-TopTenSystemErrors {
    [CmdletBinding()]
    param (
        # Target IP address or hostname within the domain
        [Parameter(Mandatory = $true)]
        [string]$ComputerName,

        [string]$OutputPath = "C:\myLogs\toptenerrors.txt",
        [string]$LogPath = "C:\Logs\logs.txt"
    )

    $outputDir = Split-Path -Path $OutputPath -Parent
    if (-not [string]::IsNullOrWhiteSpace($outputDir) -and -not (Test-Path -Path $outputDir)) {
        New-Item -Path $outputDir -ItemType Directory -Force | Out-Null
    }

    try {
        # Retrieve top 10 Error-level System events (Level 2 = Error)
        $errors = Get-WinEvent -ComputerName $ComputerName -FilterHashtable @{
            LogName = 'System'
            Level   = 2
        } -MaxEvents 10 -ErrorAction Stop |
            Select-Object TimeCreated, Id, ProviderName, LevelDisplayName, Message

        $errors | Out-File -FilePath $OutputPath -Encoding UTF8 -Width 200
        Write-ServerLog -Task "Exported top 10 System errors from $ComputerName to $OutputPath" -LogPath $LogPath

        return $errors
    }
    catch {
        Write-Warning "Failed to retrieve System errors from '$ComputerName': $_"
    }
}

# Function to register a scheduled task on a computer to run disk cleanup daily at 6 AM
function Register-DailyDiskCleanup {
    [CmdletBinding()]
    param (
        # Defaults to localhost when no target IP/host is supplied
        [string]$ComputerName = "localhost",
        [string]$TaskName = "DailyDiskCleanup6AM",
        [string]$LogPath = "C:\Logs\logs.txt"
    )

    $isLocal = ($ComputerName -eq "localhost") -or
               ($ComputerName -eq "127.0.0.1") -or
               ($ComputerName -eq $env:COMPUTERNAME)

    $registerBlock = {
        param ($Name)

        $cleanupCmd = "Remove-Item -Path '$env:windir\Temp\*','$env:TEMP\*' -Recurse -Force -ErrorAction SilentlyContinue; Clear-RecycleBin -Force -ErrorAction SilentlyContinue"
        $encodedCmd = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($cleanupCmd))

        $action = New-ScheduledTaskAction -Execute "powershell.exe" -Argument "-NoProfile -WindowStyle Hidden -EncodedCommand $encodedCmd"
        $trigger = New-ScheduledTaskTrigger -Daily -At 6:00AM
        $principal = New-ScheduledTaskPrincipal -UserId "SYSTEM" -LogonType ServiceAccount -RunLevel Highest
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable

        Register-ScheduledTask -TaskName $Name -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null
        Get-ScheduledTask -TaskName $Name | Select-Object TaskName, State
    }

    try {
        $result = if ($isLocal) {
            & $registerBlock -Name $TaskName
        }
        else {
            Invoke-Command -ComputerName $ComputerName -ScriptBlock $registerBlock -ArgumentList $TaskName -ErrorAction Stop
        }

        Write-ServerLog -Task "Registered daily 6:00 AM disk cleanup '$TaskName' on $ComputerName" -LogPath $LogPath
        return $result
    }
    catch {
        Write-Warning "Failed to schedule task '$TaskName' on '$ComputerName': $_"
    }
}

#Deploy Shared Drive (S:) Logon Script via Windows Server 2022 GPO
function Deploy-SharedDriveGPO {
    [CmdletBinding()]
    param (
        [string]$ShareName = "mickandmacks_share",
        [string]$SharePath = "C:\Shares\mickandmacks_share",
        [string]$DriveLetter = "S",
        [string]$FileServerFqdn = "server1.w2k22ad.local",
        [string]$GpoName = "Map mickandmacks_share (S:)",
        [string]$LogPath = "C:\Logs\logs.txt"
    )

    Import-Module GroupPolicy, ActiveDirectory -ErrorAction Stop

    $domain = Get-ADDomain
    $domainFqdn = $domain.DNSRoot
    $domainDn = $domain.DistinguishedName

    # Create shared folder and SMB share
    if (-not (Test-Path -Path $SharePath)) {
        New-Item -Path $SharePath -ItemType Directory -Force | Out-Null
    }
    if (-not (Get-SmbShare -Name $ShareName -ErrorAction SilentlyContinue)) {
        New-SmbShare -Name $ShareName -Path $SharePath -FullAccess "Authenticated Users" | Out-Null
    }

    # Create logon script in SYSVOL so domain clients can execute it
    $sysvolScripts = "\\$domainFqdn\SYSVOL\$domainFqdn\scripts"
    if (-not (Test-Path -Path $sysvolScripts)) {
        New-Item -Path $sysvolScripts -ItemType Directory -Force | Out-Null
    }

    $uncTarget = "\\$FileServerFqdn\$ShareName"
    $logonScriptPath = Join-Path -Path $sysvolScripts -ChildPath "Map-MicksAndMacksDrive.ps1"

    @"
`$Drive = "$DriveLetter"
`$Unc   = "$uncTarget"

if (Get-PSDrive -Name `$Drive -ErrorAction SilentlyContinue) {
    Remove-PSDrive -Name `$Drive -Force -ErrorAction SilentlyContinue
}
if (Get-SmbMapping -LocalPath "`${Drive}:" -ErrorAction SilentlyContinue) {
    net use "`${Drive}:" /delete /yes | Out-Null
}
New-PSDrive -Name `$Drive -PSProvider FileSystem -Root `$Unc -Persist -Scope Global -ErrorAction Stop | Out-Null
"@ | Set-Content -Path $logonScriptPath -Encoding UTF8

    # Create and link GPO to the domain root
    $gpo = Get-GPO -Name $GpoName -ErrorAction SilentlyContinue
    if (-not $gpo) {
        $gpo = New-GPO -Name $GpoName
    }
    if (-not ($gpo | Get-GPOInheritance -Target $domainDn -ErrorAction SilentlyContinue)) {
        New-GPLink -Name $GpoName -Target $domainDn -LinkEnabled Yes -ErrorAction SilentlyContinue
    }

    Write-ServerLog -Task "Created GPO '$GpoName' and logon script for drive ${DriveLetter}: ($uncTarget)" -LogPath $LogPath

    [PSCustomObject]@{
        GpoName      = $GpoName
        LinkedTo     = $domainDn
        UncShare     = $uncTarget
        DriveLetter  = "${DriveLetter}:"
        SysvolScript = $logonScriptPath
        NextGpmcStep = "In Group Policy Management, edit '$GpoName' -> User Configuration -> Policies -> Windows Settings -> Scripts (Logon) -> PowerShell Scripts, and add '$logonScriptPath'."
    }
}