# ==============================
# ACTIVE DIRECTORY USER PROVISIONING SCRIPT
# ==============================

# ========= CONFIG =========
$csvPath = "Z:\CSVs\User Creation\JLU\users.csv"
$logPath = "Z:\Logs\JLUuser-provisioning.log"
$credentialPath = "Z:\Credentials\JLU\temp-passwords-$(Get-Date -Format 'yyyyMMdd-HHmmss').xml"

# ========= LOGGING FUNCTION =========
function Write-Log {

    param(
        [string]$Message,
        [string]$Level = "INFO"
    )

    $timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"

    $logEntry = "$timestamp [$Level] $Message"

    Add-Content -Path $logPath -Value $logEntry
}

# ========= TEMPORARY PASSWORD FUNCTION =========
function New-TemporaryPassword {

    param([int]$Length = 16)

    $sets = @(
        'ABCDEFGHJKLMNPQRSTUVWXYZ',
        'abcdefghijkmnopqrstuvwxyz',
        '23456789',
        '!@#$%^&*'
    )
    $all = -join $sets
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()

    # Returns an unbiased random number from 0 to $Max - 1
    function Get-RandomIndex([int]$Max) {
        $byte = New-Object byte[] 1
        $limit = 256 - (256 % $Max)
        do { $rng.GetBytes($byte) } while ($byte[0] -ge $limit)
        return $byte[0] % $Max
    }

    try {
        # One character from each set, then fill from all sets
        $chars = @(foreach ($set in $sets) { $set[(Get-RandomIndex $set.Length)] })
        while ($chars.Count -lt $Length) { $chars += $all[(Get-RandomIndex $all.Length)] }

        # Shuffle so the first four positions aren't predictable
        for ($i = $chars.Count - 1; $i -gt 0; $i--) {
            $j = Get-RandomIndex ($i + 1)
            $chars[$i], $chars[$j] = $chars[$j], $chars[$i]
        }

        return -join $chars
    }
    finally {
        $rng.Dispose()
    }
}

# ==============================
# SCRIPT START
# ==============================
Write-Log "========================================"
Write-Log "User Provisioning Script Started"
Write-Log "Running as: $(whoami)"

try {

    # ========= LOAD AD MODULE =========
    Import-Module ActiveDirectory -ErrorAction Stop

    Write-Log "Active Directory module loaded successfully"

    # ========= VERIFY CSV EXISTS =========
    if (!(Test-Path $csvPath)) {

        Write-Log "CSV file not found at $csvPath" "ERROR"
        throw "CSV file missing"
    }

    Write-Log "CSV located successfully"

    # ========= PREPARE CREDENTIAL FOLDER =========
    # Checked before any user is created, so no temporary password is lost
    $credentialDir = Split-Path $credentialPath
    if (!(Test-Path $credentialDir)) {
        New-Item -ItemType Directory -Path $credentialDir -Force -ErrorAction Stop | Out-Null
    }
    $credentials = @()

    # ========= IMPORT CSV =========
    $users = Import-Csv $csvPath

    Write-Log "Loaded $($users.Count) users from CSV"

    # ==============================
    # PROCESS EACH USER
    # ==============================
    foreach ($user in $users) {

        Write-Log "----------------------------------------"
        Write-Log "Processing user: $($user.Username)"

        try {

            # ==============================
            # DEBUG LOGGING
            # ==============================
            Write-Log "FirstName = '$($user.FirstName)'"
            Write-Log "LastName = '$($user.LastName)'"
            Write-Log "Username = '$($user.Username)'"
            Write-Log "DisplayName = '$($user.DisplayName)'"
            Write-Log "EmailAddress = '$($user.EmailAddress)'"
            Write-Log "DepartmentDN = '$($user.DepartmentDN)'"
            Write-Log "SecurityGroupsDN = '$($user.SecurityGroupsDN)'"

            # ==============================
            # REQUIRED FIELD VALIDATION
            # ==============================
            if (
                -not $user.FirstName `
                -or -not $user.LastName `
                -or -not $user.Username `
                -or -not $user.DisplayName `
                -or -not $user.EmailAddress `
                -or -not $user.DepartmentDN
            ) {

                Write-Log "Missing required fields for $($user.Username)" "ERROR"
                continue
            }

            # ==============================
            # CHECK IF USER EXISTS
            # ==============================
            $existingUser = Get-ADUser `
                -Filter "SamAccountName -eq '$($user.Username)'" `
                -ErrorAction SilentlyContinue

            if ($existingUser) {

                Write-Log "User already exists: $($user.Username)" "WARN"
                continue
            }

            # ==============================
            # RESOLVE OU
            # ==============================
            $ouPath = $user.DepartmentDN.Trim()

            Write-Log "Resolved OU Path: $ouPath"

            # ==============================
            # VALIDATE OU
            # ==============================
            try {

                Get-ADOrganizationalUnit `
                    -Identity $ouPath `
                    -ErrorAction Stop | Out-Null

                Write-Log "OU validated successfully"

            }
            catch {

                Write-Log "Invalid OU Path: $ouPath" "ERROR"
                continue
            }

            # ==============================
            # CREATE USER
            # ==============================
            $securePassword = ConvertTo-SecureString (New-TemporaryPassword) -AsPlainText -Force

            New-ADUser `
                -Name $user.DisplayName `
                -DisplayName $user.DisplayName `
                -GivenName $user.FirstName `
                -Surname $user.LastName `
                -SamAccountName $user.Username `
                -UserPrincipalName $user.EmailAddress `
                -EmailAddress $user.EmailAddress `
                -Path $ouPath `
                -AccountPassword $securePassword `
                -Enabled $true `
                -ChangePasswordAtLogon $true `
                -ErrorAction Stop

            Write-Log "User created successfully: $($user.Username)"

            # Save after each user. Export-Clixml encrypts the password on Windows,
            # so only this account on this computer can read it back.
            $credentials += [PSCustomObject]@{
                Username   = $user.Username
                Credential = New-Object System.Management.Automation.PSCredential ($user.Username, $securePassword)
            }
            $credentials | Export-Clixml -Path $credentialPath -ErrorAction Stop

            # ==============================
            # PROCESS GROUPS
            # ==============================
            if ($user.SecurityGroupsDN) {

                # The web form separates groups with '|'
                $groups = $user.SecurityGroupsDN -split '\|'

                foreach ($group in $groups) {

                    $groupDN = $group.Trim()

                    if (-not $groupDN) {
                        continue
                    }

                    Write-Log "Processing group: $groupDN"

                    # ==============================
                    # VALIDATE GROUP
                    # ==============================
                    try {

                        Get-ADGroup `
                            -Identity $groupDN `
                            -ErrorAction Stop | Out-Null

                        Write-Log "Validated group: $groupDN"

                    }
                    catch {

                        Write-Log "Invalid group DN: $groupDN" "ERROR"
                        continue
                    }

                    # ==============================
                    # ADD USER TO GROUP
                    # ==============================
                    try {

                        Add-ADGroupMember `
                            -Identity $groupDN `
                            -Members $user.Username `
                            -ErrorAction Stop

                        Write-Log "Added $($user.Username) to group: $groupDN"

                    }
                    catch {

                        Write-Log "Failed to add $($user.Username) to group: $groupDN -- $($_.Exception.Message)" "ERROR"
                    }
                }
            }

            Write-Log "Finished processing user: $($user.Username)"

        }
        catch {

            Write-Log "Error processing '$($user.Username)': $($_.Exception.Message)" "ERROR"
        }
    }

    if ($credentials.Count -gt 0) {
        Write-Log "Temporary passwords for $($credentials.Count) users saved to $credentialPath"
    }

    Write-Log "User Provisioning Script Completed Successfully"

}
catch {

    Write-Log "FATAL ERROR: $($_.Exception.Message)" "ERROR"
}

Write-Log "Script Finished"
Write-Log "========================================"