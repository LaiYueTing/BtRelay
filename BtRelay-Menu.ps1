#Requires -Version 5.1
<#
.SYNOPSIS
    BtRelay.ps1 的互動式選單。

.DESCRIPTION
    以上下方向鍵選擇項目、Enter 鍵確認，也可以直接按數字快速鍵。
    主控台輸入或輸出被重新導向時（例如自動化測試），改為輸入選項代碼的文字模式。
    上次使用的中轉機位址、帳號與 SSH 埠記錄在同目錄的 BtRelay-Menu.json（不含密碼）。
#>

$ErrorActionPreference = 'Continue'
try {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
} catch {
}

$MainScript = Join-Path $PSScriptRoot 'BtRelay.ps1'
$ConfigFile = Join-Path $PSScriptRoot 'BtRelay-Menu.json'
$InstallDir = Join-Path $env:ProgramData 'BtRelay'
$QBittorrentIni = Join-Path $env:APPDATA 'qBittorrent\qBittorrent.ini'
$TunnelName = 'wg-bt'
$LineWidth = 64
$Interactive = (-not [Console]::IsInputRedirected) -and (-not [Console]::IsOutputRedirected)

# ---------------------------------------------------------------- 顯示寬度

# 主控台中，中日韓文字與全形符號佔 2 格，其餘字元佔 1 格
function Get-DisplayWidth {
    param([string]$Text)

    $width = 0
    foreach ($ch in $Text.ToCharArray()) {
        $code = [int]$ch
        if (($code -ge 0x1100 -and $code -le 0x115F) -or
            ($code -ge 0x2E80 -and $code -le 0xA4CF) -or
            ($code -ge 0xAC00 -and $code -le 0xD7A3) -or
            ($code -ge 0xF900 -and $code -le 0xFAFF) -or
            ($code -ge 0xFE30 -and $code -le 0xFE4F) -or
            ($code -ge 0xFF00 -and $code -le 0xFF60) -or
            ($code -ge 0xFFE0 -and $code -le 0xFFE6)) {
            $width += 2
        } else {
            $width += 1
        }
    }
    return $width
}

# 依顯示寬度補足空白，讓中英混合的欄位對齊
function Format-Cell {
    param(
        [string]$Text,
        [int]$Width
    )

    $pad = $Width - (Get-DisplayWidth $Text)
    if ($pad -lt 0) {
        $pad = 0
    }
    return ($Text + (' ' * $pad))
}

function Write-Cell {
    param(
        [string]$Text,
        [int]$Width,
        [string]$Color = 'Gray'
    )

    Write-Host (Format-Cell $Text $Width) -ForegroundColor $Color -NoNewline
}

function Write-Rule {
    param(
        [string]$Char = '-',
        [string]$Color = 'DarkGray'
    )

    Write-Host ('  ' + ($Char * ($script:LineWidth - 2))) -ForegroundColor $Color
}

# ---------------------------------------------------------------- 設定

function Read-MenuConfig {
    $config = [ordered]@{
        RelayHost = ''
        RelayUser = 'root'
        RelaySshPort = 22
    }
    if (Test-Path $script:ConfigFile) {
        try {
            $saved = Get-Content -LiteralPath $script:ConfigFile -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($name in @('RelayHost', 'RelayUser', 'RelaySshPort')) {
                if ($saved.PSObject.Properties[$name] -and $saved.$name) {
                    $config[$name] = $saved.$name
                }
            }
        } catch {
        }
    }
    return $config
}

function Save-MenuConfig {
    param($Config)

    $json = ConvertTo-Json -InputObject $Config
    [IO.File]::WriteAllText($script:ConfigFile, $json + "`r`n", (New-Object System.Text.UTF8Encoding($false)))
}

# ---------------------------------------------------------------- 狀態

function Get-IniValue {
    param([string]$Key)

    if (-not (Test-Path $script:QBittorrentIni)) {
        return ''
    }
    $pattern = '^{0}=(.*)$' -f [regex]::Escape($Key)
    $match = Select-String -LiteralPath $script:QBittorrentIni -Pattern $pattern -Encoding UTF8 | Select-Object -First 1
    if ($match) {
        return $match.Matches[0].Groups[1].Value.Trim()
    }
    return ''
}

# 只讀取一般使用者看得到的資訊；安裝紀錄 state.json 與 SYSTEM 排程工作僅限系統管理員讀取，改由「詳細狀態」顯示
function Get-RelayStatus {
    $service = Get-Service -Name ('WireGuardTunnel$' + $script:TunnelName) -ErrorAction SilentlyContinue
    $adapter = Get-NetAdapter -Name $script:TunnelName -ErrorAction SilentlyContinue
    $tunnelV4 = ''
    if ($adapter) {
        $address = Get-NetIPAddress -InterfaceAlias $script:TunnelName -AddressFamily IPv4 -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($address) {
            $tunnelV4 = $address.IPAddress
        }
    }
    $qb = Get-Process -Name qbittorrent -ErrorAction SilentlyContinue | Select-Object -First 1
    $qbInterface = Get-IniValue 'Session\InterfaceName'
    $qbPort = Get-IniValue 'Session\Port'
    $listening = $false
    if ($qb -and $tunnelV4 -and $qbPort -match '^\d+$') {
        $listen = Get-NetTCPConnection -State Listen -LocalAddress $tunnelV4 -LocalPort ([int]$qbPort) -ErrorAction SilentlyContinue
        $listening = ($null -ne $listen)
    }
    $tempItems = @(Get-ChildItem -Path $env:TEMP -Force -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match '^BtRelay-[0-9a-f]{32}(\.log)?$' })

    return [pscustomobject]@{
        DirExists = (Test-Path $script:InstallDir)
        Service = $service
        Adapter = $adapter
        TunnelV4 = $tunnelV4
        QbRunning = ($null -ne $qb)
        QbInterface = $qbInterface
        QbPort = $qbPort
        Listening = $listening
        TempCount = $tempItems.Count
    }
}

# ---------------------------------------------------------------- 畫面

function Show-Header {
    try {
        Clear-Host
    } catch {
    }
    Write-Host ''
    Write-Host '  BtRelay 中轉工具' -ForegroundColor Cyan -NoNewline
    Write-Host '    qBittorrent 經 WireGuard 中轉機進出' -ForegroundColor DarkGray
    Write-Rule '=' 'DarkCyan'
    Write-Host ''
}

function Write-StatusRow {
    param(
        [string]$Label,
        [string]$Value,
        [string]$Color,
        [string]$Note = ''
    )

    Write-Host '  ' -NoNewline
    Write-Cell $Label 14 'DarkGray'
    if ($Note) {
        Write-Cell $Value 16 $Color
        Write-Host $Note -ForegroundColor DarkGray
    } else {
        Write-Host $Value -ForegroundColor $Color
    }
}

function Show-Status {
    param($Status)

    if ($Status.DirExists) {
        Write-StatusRow '安裝目錄' '已建立' 'Green' $script:InstallDir
    } else {
        Write-StatusRow '安裝目錄' '未建立' 'DarkGray' $script:InstallDir
    }

    if ($Status.Service) {
        $color = 'Yellow'
        if ($Status.Service.Status -eq 'Running') {
            $color = 'Green'
        }
        Write-StatusRow '隧道服務' ([string]$Status.Service.Status) $color $Status.Service.Name
    } else {
        Write-StatusRow '隧道服務' '不存在' 'DarkGray'
    }

    if ($Status.Adapter) {
        $color = 'Yellow'
        if ($Status.Adapter.Status -eq 'Up') {
            $color = 'Green'
        }
        Write-StatusRow '隧道介面' ([string]$Status.Adapter.Status) $color $Status.TunnelV4
    } else {
        Write-StatusRow '隧道介面' '不存在' 'DarkGray'
    }

    $binding = '未綁定'
    if ($Status.QbInterface) {
        $binding = '綁定 ' + $Status.QbInterface
    }
    $bindingNote = '{0}，埠 {1}' -f $binding, $Status.QbPort
    if (-not $Status.QbRunning) {
        Write-StatusRow 'qBittorrent' '未執行' 'DarkGray' $bindingNote
    } elseif ($Status.Listening) {
        Write-StatusRow 'qBittorrent' '監聽中' 'Green' ('{0}:{1}' -f $Status.TunnelV4, $Status.QbPort)
    } else {
        Write-StatusRow 'qBittorrent' '未在隧道監聽' 'Yellow' $bindingNote
    }

    if ($Status.TempCount -gt 0) {
        Write-StatusRow '暫存殘留' ('{0} 個' -f $Status.TempCount) 'Yellow' '%TEMP%\BtRelay-*'
    } else {
        Write-StatusRow '暫存殘留' '無' 'Green'
    }

    # 元件不齊全：安裝或移除曾經中斷
    $parts = @($Status.DirExists, ($null -ne $Status.Service))
    $present = @($parts | Where-Object { $_ }).Count
    if ($present -gt 0 -and $present -lt $parts.Count) {
        Write-Host ''
        Write-Host '  元件不齊全：安裝或移除曾經中斷。可執行「移除」或「清除殘留檔案」。' -ForegroundColor Yellow
    }
    Write-Host ''
    Write-Rule
}

# ---------------------------------------------------------------- 互動元件

# 單選清單：回傳選取項目的 Key；按 Esc 回傳 $null；文字模式輸入無效時回傳空字串
function Select-MenuItem {
    param(
        [object[]]$Items,
        [int]$Default = 0,
        [string]$Footer = '上下鍵：選擇  Enter：確認  數字鍵：快速選擇  Esc：離開'
    )

    if (-not $script:Interactive) {
        foreach ($item in $Items) {
            Write-Host ('  [{0}] {1}' -f $item.Key, $item.Label)
        }
        $text = Read-Host '  請輸入選項'
        if ($null -eq $text) {
            return $null
        }
        $text = $text.Trim().ToUpper()
        foreach ($item in $Items) {
            if ($item.Key -eq $text) {
                return $item.Key
            }
        }
        return ''
    }

    $index = [Math]::Max(0, [Math]::Min($Default, $Items.Count - 1))
    $top = [Console]::CursorTop
    $cursorVisible = [Console]::CursorVisible
    [Console]::CursorVisible = $false
    try {
        while ($true) {
            [Console]::SetCursorPosition(0, $top)
            for ($i = 0; $i -lt $Items.Count; $i++) {
                $text = '[{0}] {1}' -f $Items[$i].Key, $Items[$i].Label
                if ($i -eq $index) {
                    Write-Host '  ' -NoNewline
                    Write-Host (Format-Cell (' > ' + $text) ($script:LineWidth - 2)) -ForegroundColor Black -BackgroundColor Cyan
                } else {
                    Write-Host (Format-Cell ('     ' + $text) $script:LineWidth)
                }
            }
            Write-Host (Format-Cell '' $script:LineWidth)
            Write-Host (Format-Cell ('  ' + $Items[$index].Hint) $script:LineWidth) -ForegroundColor DarkGray
            Write-Host (Format-Cell '' $script:LineWidth)
            Write-Host (Format-Cell ('  ' + $Footer) $script:LineWidth) -ForegroundColor DarkGray

            $key = [Console]::ReadKey($true)
            switch ($key.Key) {
                'UpArrow' {
                    $index = ($index - 1 + $Items.Count) % $Items.Count
                }
                'DownArrow' {
                    $index = ($index + 1) % $Items.Count
                }
                'Home' {
                    $index = 0
                }
                'End' {
                    $index = $Items.Count - 1
                }
                'Enter' {
                    return $Items[$index].Key
                }
                'Escape' {
                    return $null
                }
                default {
                    $char = ([string]$key.KeyChar).ToUpper()
                    foreach ($item in $Items) {
                        if ($char -and $item.Key -eq $char) {
                            return $item.Key
                        }
                    }
                }
            }
        }
    } finally {
        [Console]::CursorVisible = $cursorVisible
    }
}

function Confirm-Action {
    param([string]$Question)

    Write-Host ''
    Write-Host ('  ' + $Question) -ForegroundColor Yellow
    Write-Host ''
    $items = @(
        [pscustomobject]@{ Key = 'Y'; Label = '確定執行'; Hint = '' },
        [pscustomobject]@{ Key = 'N'; Label = '取消'; Hint = '' }
    )
    $answer = Select-MenuItem -Items $items -Default 1 -Footer '上下鍵：選擇  Enter：確認  Y / N：快速選擇'
    return ($answer -eq 'Y')
}

function Wait-AnyKey {
    Write-Host ''
    if ($script:Interactive) {
        Write-Host '  按任意鍵返回選單 ...' -ForegroundColor DarkGray
        [Console]::ReadKey($true) | Out-Null
        return $true
    }
    $text = Read-Host '  按 Enter 鍵返回選單'
    return ($null -ne $text)
}

# 帶預設值的文字輸入；直接按 Enter 採用預設值
function Read-Value {
    param(
        [string]$Prompt,
        [string]$Default = ''
    )

    $label = '  ' + $Prompt
    if ($Default) {
        $label += ' [' + $Default + ']'
    }
    $text = Read-Host $label
    if ($null -eq $text) {
        return $null
    }
    $text = $text.Trim()
    if (-not $text) {
        return $Default
    }
    return $text
}

# 詢問中轉機連線資訊並記錄；位址空白時回傳 $null 表示取消
function Read-RelayTarget {
    $config = Read-MenuConfig
    Write-Host '  中轉機連線資訊（直接按 Enter 採用括號內的值）' -ForegroundColor White
    Write-Host ''
    $relayHost = Read-Value '中轉機位址' $config.RelayHost
    if (-not $relayHost) {
        Write-Host '  未輸入中轉機位址，已取消。' -ForegroundColor Yellow
        return $null
    }
    $relayUser = Read-Value 'SSH 帳號' $config.RelayUser
    $relayPort = Read-Value 'SSH 埠' ([string]$config.RelaySshPort)
    if ($relayPort -notmatch '^\d+$') {
        Write-Host '  SSH 埠必須是數字，已取消。' -ForegroundColor Yellow
        return $null
    }
    $config.RelayHost = $relayHost
    $config.RelayUser = $relayUser
    $config.RelaySshPort = [int]$relayPort
    Save-MenuConfig $config
    return $config
}

# 詢問中轉機密碼；空白代表使用 SSH 金鑰
function Read-RelayPassword {
    Write-Host ''
    try {
        $secure = Read-Host '  中轉機 SSH 密碼（使用 SSH 金鑰請直接按 Enter）' -AsSecureString
    } catch {
        return ''
    }
    if ($null -eq $secure -or $secure.Length -eq 0) {
        return ''
    }
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
    try {
        return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
    } finally {
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
    }
}

# 以只有目前使用者可讀的暫存檔傳遞密碼，避免密碼出現在命令列；BtRelay.ps1 讀取後會刪除整個目錄
function New-PasswordArguments {
    param([string]$Password)

    if (-not $Password) {
        return @('-UseSshKey')
    }
    $dir = Join-Path $env:TEMP ('BtRelay-{0}' -f [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $grant = '*{0}:(OI)(CI)F' -f [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    & icacls.exe $dir /inheritance:r /grant:r $grant | Out-Null
    $file = Join-Path $dir 'relay.pw'
    [IO.File]::WriteAllText($file, $Password, (New-Object System.Text.UTF8Encoding($false)))
    return @('-RelayPasswordFile', $file)
}

# 以同一個主控台執行主腳本，保留顏色並即時顯示進度；回傳結束代碼
function Invoke-Main {
    param(
        [string[]]$Arguments,
        [switch]$KeepScreen
    )

    if (-not $KeepScreen) {
        try {
            Clear-Host
        } catch {
        }
    }
    $quoted = foreach ($arg in $Arguments) {
        if ($arg.StartsWith('-')) {
            $arg
        } else {
            '"{0}"' -f $arg
        }
    }
    $argumentLine = '-NoProfile -ExecutionPolicy Bypass -File "{0}" {1}' -f $script:MainScript, ($quoted -join ' ')
    $process = Start-Process -FilePath 'powershell.exe' -ArgumentList $argumentLine -NoNewWindow -Wait -PassThru

    # 主腳本異常中止時，密碼暫存目錄可能還在
    $index = [Array]::IndexOf($Arguments, '-RelayPasswordFile')
    if ($index -ge 0 -and ($index + 1) -lt $Arguments.Count) {
        $dir = Split-Path -Parent $Arguments[$index + 1]
        if (Test-Path $dir) {
            Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    return $process.ExitCode
}

function Get-InstallArguments {
    param($Target)

    return @(
        '-Action', 'Install',
        '-RelayHost', $Target.RelayHost,
        '-RelayUser', $Target.RelayUser,
        '-RelaySshPort', ([string]$Target.RelaySshPort)
    )
}

# ================================================================ 主流程

if (-not (Test-Path $MainScript)) {
    Write-Host ('找不到主腳本：{0}' -f $MainScript) -ForegroundColor Red
    exit 2
}

$menuItems = @(
    [pscustomobject]@{ Key = '1'; Label = '安裝'; Hint = '設定中轉機、建立隧道與路由、設定 qBittorrent；需先完全結束 qBittorrent。' },
    [pscustomobject]@{ Key = '2'; Label = '重新部署'; Hint = '先完整移除（含中轉機設定），成功後再重新安裝。' },
    [pscustomobject]@{ Key = '3'; Label = '移除'; Hint = '移除電腦端與中轉機端的所有設定，並還原 qBittorrent 設定。' },
    [pscustomobject]@{ Key = '4'; Label = '測試'; Hint = '驗證 IPv4 / IPv6 分流、傳入連線與 qBittorrent 洩漏。' },
    [pscustomobject]@{ Key = '5'; Label = '詳細狀態'; Hint = '顯示安裝紀錄、路由與 WireGuard 交握資訊（需系統管理員）。' },
    [pscustomobject]@{ Key = '6'; Label = '清除殘留檔案'; Hint = '刪除中斷留下的暫存檔；沒有安裝紀錄時一併清除安裝目錄。' },
    [pscustomobject]@{ Key = 'R'; Label = '重新整理狀態'; Hint = '重新讀取目前狀態。' },
    [pscustomobject]@{ Key = '0'; Label = '離開'; Hint = '關閉此選單。' }
)
$lastIndex = 0

while ($true) {
    Show-Header
    $status = Get-RelayStatus
    Show-Status -Status $status

    $choice = Select-MenuItem -Items $menuItems -Default $lastIndex
    if ($null -eq $choice -or $choice -eq '0') {
        break
    }
    if ($choice -eq '') {
        Write-Host '  無效的選項。' -ForegroundColor Yellow
        continue
    }
    for ($i = 0; $i -lt $menuItems.Count; $i++) {
        if ($menuItems[$i].Key -eq $choice) {
            $lastIndex = $i
        }
    }

    $ran = $false
    switch ($choice) {
        '1' {
            Show-Header
            if ($status.DirExists) {
                Write-Host '  已經安裝（安裝目錄存在）。要重新安裝請選「重新部署」。' -ForegroundColor Yellow
                $ran = $true
                break
            }
            $target = Read-RelayTarget
            if ($target) {
                $password = Read-RelayPassword
                Invoke-Main ((Get-InstallArguments $target) + (New-PasswordArguments $password)) | Out-Null
                $ran = $true
            }
        }
        '2' {
            Show-Header
            $target = Read-RelayTarget
            if ($target) {
                $password = Read-RelayPassword
                if (Confirm-Action ('先完整移除，再重新安裝到 {0}@{1}，確定嗎？' -f $target.RelayUser, $target.RelayHost)) {
                    if ($status.DirExists) {
                        Invoke-Main (@('-Action', 'Uninstall') + (New-PasswordArguments $password)) | Out-Null
                    }
                    if (Test-Path $InstallDir) {
                        Write-Host ''
                        Write-Host '  移除未完成，已停止重新安裝。請依上方訊息處理後再試一次。' -ForegroundColor Red
                    } else {
                        Write-Host ''
                        Invoke-Main ((Get-InstallArguments $target) + (New-PasswordArguments $password)) -KeepScreen:$status.DirExists | Out-Null
                    }
                    $ran = $true
                }
            }
        }
        '3' {
            Show-Header
            if (-not $status.DirExists) {
                Write-Host '  未安裝（安裝目錄不存在）。殘留的服務或排程請用「清除殘留檔案」。' -ForegroundColor Yellow
                $ran = $true
                break
            }
            Write-Host '  選擇移除範圍' -ForegroundColor White
            Write-Host ''
            $scopeItems = @(
                [pscustomobject]@{ Key = '1'; Label = '完整移除'; Hint = '電腦端與中轉機端都移除；需要中轉機密碼或 SSH 金鑰。' },
                [pscustomobject]@{ Key = '2'; Label = '只移除電腦端'; Hint = '中轉機已不存在或無法連線時使用，中轉機上的設定不會清除。' }
            )
            $scope = Select-MenuItem -Items $scopeItems -Footer '上下鍵：選擇  Enter：確認  Esc：取消'
            if ($scope -eq '1') {
                $password = Read-RelayPassword
                Invoke-Main (@('-Action', 'Uninstall') + (New-PasswordArguments $password)) | Out-Null
                $ran = $true
            } elseif ($scope -eq '2') {
                if (Confirm-Action '中轉機上的 WireGuard 與轉送規則會保留，確定只移除電腦端嗎？') {
                    Invoke-Main @('-Action', 'Uninstall', '-SkipRelay') | Out-Null
                    $ran = $true
                }
            }
        }
        '4' {
            Invoke-Main @('-Action', 'Test') | Out-Null
            $ran = $true
        }
        '5' {
            Invoke-Main @('-Action', 'Status') | Out-Null
            $ran = $true
        }
        '6' {
            Invoke-Main @('-Action', 'Cleanup') | Out-Null
            $ran = $true
        }
        'R' {
        }
    }

    if ($ran) {
        if (-not (Wait-AnyKey)) {
            break
        }
    }
}
