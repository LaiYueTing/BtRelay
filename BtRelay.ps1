<#
.SYNOPSIS
    BtRelay：讓 qBittorrent 的 BT 流量經由 Linux 中轉機（WireGuard + DNAT/SNAT）進出，
    其他程式維持使用原本的實體網路。

.DESCRIPTION
    動作（-Action）：
      Install    安裝 WireGuard、設定中轉機、建立隧道服務與路由維護排程、設定 qBittorrent
      Uninstall  完整移除電腦端與中轉機端的所有設定，還原修改過的檔案與登錄檔
      Status     顯示安裝狀態
      Test       驗證分流（未綁定走實體 IP、綁定走中轉機 IP）、傳入連線與 qBittorrent 洩漏
      Cleanup    清除中斷執行留下的暫存檔；沒有安裝紀錄時，一併清除 C:\ProgramData\BtRelay 與孤立的排程、隧道服務

    中轉機需求：Debian / Ubuntu（apt）或 RHEL 系（dnf）、root 或免密碼 sudo、iptables。
                不支援執行中的 firewalld。
    電腦需求：Windows 10 / 11、Windows OpenSSH 用戶端、系統管理員權限（會自動提升權限）。

    檔案位置：
      電腦端    C:\ProgramData\BtRelay\（隧道設定、路由腳本、安裝紀錄）
      中轉機端  /etc/wireguard/wgbt0.conf、/etc/wireguard/bt-relay/、/etc/sysctl.d/99-bt-relay.conf

    注意：本檔案必須以 UTF-8 BOM 儲存，Windows PowerShell 5.1 才能正確讀取中文。

.EXAMPLE
    .\BtRelay.ps1 -Action Install -RelayHost 203.0.113.10 -RelayPassword 'secret'

.EXAMPLE
    .\BtRelay.ps1 -Action Install -RelayHost 203.0.113.10 -RelayIPv6 2001:db8::10 -UseSshKey

.EXAMPLE
    .\BtRelay.ps1 -Action Test

.EXAMPLE
    .\BtRelay.ps1 -Action Uninstall -RelayPassword 'secret'
#>
[CmdletBinding()]
param(
    [ValidateSet('Install', 'Uninstall', 'Status', 'Test', 'Cleanup')]
    [string]$Action = 'Status',

    [string]$RelayHost,
    [string]$RelayUser = 'root',
    [int]$RelaySshPort = 22,
    [string]$RelayPassword,
    [switch]$UseSshKey,

    # 中轉機上已在服務商面板指派的專用 IPv6（選用）；指定後該位址全部埠轉給電腦
    [string]$RelayIPv6 = '',

    [int]$WgPort = 41820,
    # 轉送範圍須避開 Windows 動態連接埠範圍（49152-65535），否則 WinNAT 開機時的隨機保留會讓 qBittorrent 綁不到埠
    [int]$PortRangeStart = 42000,
    [int]$PortRangeEnd = 43000,
    [int]$QbPort = 42001,
    [string]$TunnelName = 'wg-bt',
    [string]$TunnelV4Prefix = '10.77.0',
    [string]$TunnelV6Prefix = 'fd77::',

    [switch]$SkipQBittorrent,
    [string]$QBittorrentIni = (Join-Path $env:APPDATA 'qBittorrent\qBittorrent.ini'),
    [int]$QBittorrentWaitSeconds = 300,

    # Uninstall：保留 WireGuard 程式；略過中轉機清理（例如中轉機已不存在）
    [switch]$KeepWireGuard,
    [switch]$SkipRelay,

    # 內部使用（自動提升權限時傳遞）
    [string]$RelayPasswordFile,
    [string]$LogPath
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$InstallDir = Join-Path $env:ProgramData 'BtRelay'
$StateFile = Join-Path $InstallDir 'state.json'
$KnownHostsFile = Join-Path $InstallDir 'known_hosts'
$RoutesScriptFile = Join-Path $InstallDir 'routes.ps1'
$TaskName = 'BtRelay-Routes'
$TunnelMetric = 9999
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$Utf8Bom = New-Object System.Text.UTF8Encoding($true)
$script:SshTempDir = $null
$script:SshOptions = @()

#region 中轉機端腳本（bash）

$RelayScript = @'
#!/bin/bash
# BtRelay 中轉機端腳本
# 用法：relay.sh install|uninstall|status [選項]
set -eu

BASE=/etc/wireguard/bt-relay
STATE="${BASE}/state.env"
WG_IF=wgbt0
WG_CONF="/etc/wireguard/${WG_IF}.conf"
SYSCTL_FILE=/etc/sysctl.d/99-bt-relay.conf

ACTION="${1:-status}"
if [ $# -gt 0 ]; then
    shift
fi

PC_PUB=""
WG_PORT=41820
RANGE_START=42000
RANGE_END=43000
V4P=10.77.0
V6P="fd77::"
RELAY_V6=""
MTU=1420

while [ $# -gt 0 ]; do
    case "$1" in
        --pc-pub)
            PC_PUB="$2"
            shift 2
            ;;
        --wg-port)
            WG_PORT="$2"
            shift 2
            ;;
        --range-start)
            RANGE_START="$2"
            shift 2
            ;;
        --range-end)
            RANGE_END="$2"
            shift 2
            ;;
        --v4p)
            V4P="$2"
            shift 2
            ;;
        --v6p)
            V6P="$2"
            shift 2
            ;;
        --relay-v6)
            RELAY_V6="$2"
            shift 2
            ;;
        --mtu)
            MTU="$2"
            shift 2
            ;;
        *)
            echo "ERROR: 未知參數 $1" >&2
            exit 2
            ;;
    esac
done

die() {
    echo "ERROR: $*" >&2
    exit 1
}

write_rules_script() {
    cat > "${BASE}/rules.sh" <<'RULES'
#!/bin/bash
# BtRelay 轉送規則：由 wg-quick PostUp / PostDown 呼叫（up|down）
set -u
. /etc/wireguard/bt-relay/state.env

MODE="$1"
FAILED=0
if [ "$MODE" = "up" ]; then
    INS="-I"
    APP="-A"
else
    INS="-D"
    APP="-D"
fi

run() {
    if [ "$MODE" = "up" ]; then
        "$@" || FAILED=1
    else
        "$@" 2>/dev/null || true
    fi
}

PC4="${V4P}.2"
PC6="${V6P}2"
PORTS="${RANGE_START}:${RANGE_END}"

# IPv4：明確放行轉送（Docker 等可能將 FORWARD policy 設為 DROP）
run iptables $INS FORWARD -i "$WG_IF" -o "$WAN_IF" -s "$PC4" -j ACCEPT
run iptables $INS FORWARD -i "$WAN_IF" -o "$WG_IF" -d "$PC4" -j ACCEPT
run iptables -t nat $APP PREROUTING -i "$WAN_IF" -d "$PUB4" -p tcp --dport "$PORTS" -j DNAT --to-destination "$PC4"
run iptables -t nat $APP PREROUTING -i "$WAN_IF" -d "$PUB4" -p udp --dport "$PORTS" -j DNAT --to-destination "$PC4"
run iptables -t nat $APP POSTROUTING -s "$PC4" -o "$WAN_IF" -j SNAT --to-source "$PUB4"
run iptables -t mangle $INS FORWARD -o "$WG_IF" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu
run iptables -t mangle $INS FORWARD -i "$WG_IF" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu

if [ "$V6_MODE" != "none" ]; then
    if [ "$ADD_V6" = "1" ]; then
        if [ "$MODE" = "up" ]; then
            # preferred_lft 0：不讓中轉機本身拿這個位址當來源
            ip -6 addr add "${PUB6}/128" dev "$WAN_IF" nodad preferred_lft 0 2>/dev/null || true
        else
            ip -6 addr del "${PUB6}/128" dev "$WAN_IF" 2>/dev/null || true
        fi
    fi
    run ip6tables $INS FORWARD -i "$WG_IF" -o "$WAN_IF" -s "$PC6" -j ACCEPT
    run ip6tables $INS FORWARD -i "$WAN_IF" -o "$WG_IF" -d "$PC6" -j ACCEPT
    if [ "$V6_MODE" = "dedicated" ]; then
        run ip6tables -t nat $APP PREROUTING -i "$WAN_IF" -d "$PUB6" -p tcp -j DNAT --to-destination "$PC6"
        run ip6tables -t nat $APP PREROUTING -i "$WAN_IF" -d "$PUB6" -p udp -j DNAT --to-destination "$PC6"
    else
        run ip6tables -t nat $APP PREROUTING -i "$WAN_IF" -d "$PUB6" -p tcp --dport "$PORTS" -j DNAT --to-destination "$PC6"
        run ip6tables -t nat $APP PREROUTING -i "$WAN_IF" -d "$PUB6" -p udp --dport "$PORTS" -j DNAT --to-destination "$PC6"
    fi
    run ip6tables -t nat $APP POSTROUTING -s "$PC6" -o "$WAN_IF" -j SNAT --to-source "$PUB6"
    run ip6tables -t mangle $INS FORWARD -o "$WG_IF" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu
    run ip6tables -t mangle $INS FORWARD -i "$WG_IF" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu
fi

exit $FAILED
RULES
    chmod 700 "${BASE}/rules.sh"
}

do_install() {
    if [ "$(id -u)" -ne 0 ]; then
        die "需要 root 權限（或免密碼 sudo）"
    fi
    if [ -z "$PC_PUB" ]; then
        die "缺少 --pc-pub"
    fi
    if [ -f "$STATE" ]; then
        die "中轉機已安裝 BtRelay，請先執行 uninstall"
    fi
    if ip link show "$WG_IF" >/dev/null 2>&1; then
        die "介面 ${WG_IF} 已存在"
    fi
    for cmd in ip iptables ip6tables sysctl systemctl ss; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            die "缺少指令 ${cmd}"
        fi
    done
    if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
        die "偵測到執行中的 firewalld，本腳本未支援"
    fi
    if [ "$WG_PORT" -ge "$RANGE_START" ] && [ "$WG_PORT" -le "$RANGE_END" ]; then
        die "WireGuard 埠 ${WG_PORT} 落在轉送範圍 ${RANGE_START}-${RANGE_END} 內"
    fi
    if ss -Hlun "sport = :${WG_PORT}" 2>/dev/null | grep -q .; then
        die "UDP ${WG_PORT} 已被占用"
    fi

    WAN_IF=$(ip -4 route show default | awk '{for (i = 1; i <= NF; i++) if ($i == "dev") {print $(i + 1); exit}}')
    if [ -z "$WAN_IF" ]; then
        die "找不到 IPv4 預設路由介面"
    fi
    PUB4=$(ip -4 -o addr show dev "$WAN_IF" scope global | awk '{print $4}' | cut -d/ -f1 | head -n 1)
    if [ -z "$PUB4" ]; then
        die "介面 ${WAN_IF} 沒有 IPv4 位址"
    fi

    V6_MODE=none
    PUB6=""
    ADD_V6=0
    if [ -n "$RELAY_V6" ]; then
        V6_MODE=dedicated
        PUB6="$RELAY_V6"
        if [ -z "$(ip -6 -o addr show dev "$WAN_IF" to "${RELAY_V6}/128" 2>/dev/null)" ]; then
            ADD_V6=1
        fi
    elif ip -6 route show default 2>/dev/null | grep -q .; then
        PUB6=$(ip -6 -o addr show dev "$WAN_IF" scope global | grep -v -e temporary -e deprecated -e tentative | awk '{print $4}' | cut -d/ -f1 | head -n 1)
        if [ -n "$PUB6" ]; then
            V6_MODE=shared
        fi
    fi

    ETC_WG_EXISTED=0
    if [ -d /etc/wireguard ]; then
        ETC_WG_EXISTED=1
    fi
    PREV_IPV4_FWD=$(sysctl -n net.ipv4.ip_forward)
    PREV_IPV6_FWD=$(sysctl -n net.ipv6.conf.all.forwarding 2>/dev/null || echo 0)
    PREV_ACCEPT_RA=$(sysctl -n "net.ipv6.conf.${WAN_IF}.accept_ra" 2>/dev/null || echo 1)

    WG_INSTALLED_BY_US=0
    if ! command -v wg >/dev/null 2>&1 || ! command -v wg-quick >/dev/null 2>&1; then
        if command -v apt-get >/dev/null 2>&1; then
            export DEBIAN_FRONTEND=noninteractive
            if ! apt-get install -y -q wireguard-tools >/dev/null 2>&1; then
                apt-get update -q >/dev/null 2>&1 || true
                apt-get install -y -q wireguard-tools >/dev/null 2>&1 || die "安裝 wireguard-tools 失敗"
            fi
        elif command -v dnf >/dev/null 2>&1; then
            dnf install -y -q wireguard-tools >/dev/null 2>&1 || die "安裝 wireguard-tools 失敗"
        else
            die "找不到 apt-get 或 dnf，無法安裝 wireguard-tools"
        fi
        WG_INSTALLED_BY_US=1
    fi

    mkdir -p "$BASE"
    chmod 700 "$BASE"
    umask 077
    wg genkey > "${BASE}/relay.key"
    RELAY_PUB=$(wg pubkey < "${BASE}/relay.key")

    UFW_RULE=0
    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
        ufw allow "${WG_PORT}/udp" comment btrelay >/dev/null
        UFW_RULE=1
    fi

    cat > "$STATE" <<EOF
WG_IF=${WG_IF}
WAN_IF=${WAN_IF}
PUB4=${PUB4}
PUB6=${PUB6}
V6_MODE=${V6_MODE}
ADD_V6=${ADD_V6}
V4P=${V4P}
V6P=${V6P}
RANGE_START=${RANGE_START}
RANGE_END=${RANGE_END}
WG_PORT=${WG_PORT}
PREV_IPV4_FWD=${PREV_IPV4_FWD}
PREV_IPV6_FWD=${PREV_IPV6_FWD}
PREV_ACCEPT_RA=${PREV_ACCEPT_RA}
WG_INSTALLED_BY_US=${WG_INSTALLED_BY_US}
UFW_RULE=${UFW_RULE}
ETC_WG_EXISTED=${ETC_WG_EXISTED}
EOF

    write_rules_script

    ADDR="${V4P}.1/30"
    PEER_IPS="${V4P}.2/32"
    if [ "$V6_MODE" != "none" ]; then
        ADDR="${ADDR}, ${V6P}1/64"
        PEER_IPS="${PEER_IPS}, ${V6P}2/128"
    fi
    {
        echo "[Interface]"
        echo "Address = ${ADDR}"
        echo "ListenPort = ${WG_PORT}"
        echo "PrivateKey = $(cat "${BASE}/relay.key")"
        echo "MTU = ${MTU}"
        echo "PostUp = ${BASE}/rules.sh up"
        echo "PostDown = ${BASE}/rules.sh down"
        echo ""
        echo "[Peer]"
        echo "PublicKey = ${PC_PUB}"
        echo "AllowedIPs = ${PEER_IPS}"
    } > "$WG_CONF"
    chmod 600 "$WG_CONF"

    {
        if [ "$V6_MODE" != "none" ] && [ "$PREV_ACCEPT_RA" = "1" ]; then
            # 開啟 IPv6 轉送後，accept_ra=1 會停止接受 RA；改為 2 以保留中轉機自身的 IPv6
            echo "net.ipv6.conf.${WAN_IF}.accept_ra = 2"
        fi
        echo "net.ipv4.ip_forward = 1"
        if [ "$V6_MODE" != "none" ]; then
            echo "net.ipv6.conf.all.forwarding = 1"
        fi
    } > "$SYSCTL_FILE"
    sysctl -q -p "$SYSCTL_FILE"

    if ! systemctl enable --now "wg-quick@${WG_IF}" >/dev/null 2>&1; then
        journalctl -u "wg-quick@${WG_IF}" -n 20 --no-pager >&2 || true
        die "啟動 wg-quick@${WG_IF} 失敗"
    fi

    V6_OK=none
    if [ "$V6_MODE" != "none" ]; then
        if ping -6 -c 2 -W 2 -I "$PUB6" 2001:4860:4860::8888 >/dev/null 2>&1; then
            V6_OK=yes
        else
            V6_OK=no
        fi
    fi

    echo "RELAY_PUB=${RELAY_PUB}"
    echo "RELAY_V4=${PUB4}"
    echo "RELAY_V6=${PUB6}"
    echo "V6_MODE=${V6_MODE}"
    echo "V6_OK=${V6_OK}"
    echo "WAN_IF=${WAN_IF}"
    echo "WG_INSTALLED_BY_US=${WG_INSTALLED_BY_US}"
}

do_uninstall() {
    if [ "$(id -u)" -ne 0 ]; then
        die "需要 root 權限（或免密碼 sudo）"
    fi
    if [ ! -f "$STATE" ]; then
        echo "RESULT=not_installed"
        return 0
    fi
    . "$STATE"

    systemctl disable --now "wg-quick@${WG_IF}" >/dev/null 2>&1 || true
    if ip link show "$WG_IF" >/dev/null 2>&1; then
        "${BASE}/rules.sh" down >/dev/null 2>&1 || true
        ip link del "$WG_IF" 2>/dev/null || true
    fi
    if [ "$UFW_RULE" = "1" ] && command -v ufw >/dev/null 2>&1; then
        ufw delete allow "${WG_PORT}/udp" >/dev/null 2>&1 || true
    fi

    rm -f "$SYSCTL_FILE"
    sysctl -q -w "net.ipv4.ip_forward=${PREV_IPV4_FWD}" || true
    sysctl -q -w "net.ipv6.conf.all.forwarding=${PREV_IPV6_FWD}" 2>/dev/null || true
    sysctl -q -w "net.ipv6.conf.${WAN_IF}.accept_ra=${PREV_ACCEPT_RA}" 2>/dev/null || true

    rm -f "$WG_CONF"
    rm -rf "$BASE"

    if [ "$WG_INSTALLED_BY_US" = "1" ]; then
        if command -v apt-get >/dev/null 2>&1; then
            DEBIAN_FRONTEND=noninteractive apt-get purge -y -q wireguard-tools >/dev/null 2>&1 || true
        elif command -v dnf >/dev/null 2>&1; then
            dnf remove -y -q wireguard-tools >/dev/null 2>&1 || true
        fi
    fi
    if [ "$ETC_WG_EXISTED" = "0" ] && [ -d /etc/wireguard ]; then
        rmdir /etc/wireguard 2>/dev/null || true
    fi
    echo "RESULT=uninstalled"
}

do_status() {
    if [ ! -f "$STATE" ]; then
        echo "RESULT=not_installed"
        return 0
    fi
    . "$STATE"
    echo "RESULT=installed"
    echo "SERVICE=$(systemctl is-active "wg-quick@${WG_IF}" 2>/dev/null || true)"
    echo "PUB4=${PUB4} PUB6=${PUB6} V6_MODE=${V6_MODE}"
    wg show "$WG_IF" 2>/dev/null | sed 's/^/  /' || true
}

case "$ACTION" in
    install)
        do_install
        ;;
    uninstall)
        do_uninstall
        ;;
    status)
        do_status
        ;;
    *)
        die "未知動作 ${ACTION}"
        ;;
esac
'@

#endregion

#region 電腦端路由維護腳本（安裝到 C:\ProgramData\BtRelay\routes.ps1）

$RoutesScript = @'
# BtRelay 路由維護腳本（由隧道 PostUp 與排程工作以 SYSTEM 身分執行）
# 原理：
#   1. 實體上行介面加上 0.0.0.0/1 + 128.0.0.0/1（metric 同原預設路由），一般流量路徑不變。
#   2. 隧道介面加上相同的 /1（metric 9999），只有綁定隧道位址的程式（qBittorrent）會使用。
#   3. Windows 在 PPPoE（RAS）連線時，綁定來源的 IPv4 查詢不會使用其他介面的 0.0.0.0/0，因此改用 /1。
#   4. 安全原則：實體 /1 路由不齊全時，移除隧道 /1 路由，避免全機流量被導入隧道。
$ErrorActionPreference = 'SilentlyContinue'

$baseDir = $PSScriptRoot
$config = Get-Content -Path (Join-Path $baseDir 'state.json') -Raw | ConvertFrom-Json
$trackFile = Join-Path $baseDir 'routes-state.json'
$logFile = Join-Path $baseDir 'routes.log'
$halfRoutes = @('0.0.0.0/1', '128.0.0.0/1')
$tunnelMetric = 9999

function Write-RouteLog {
    param([string]$Message)

    if ((Test-Path $logFile) -and ((Get-Item $logFile).Length -gt 262144)) {
        Remove-Item -Path $logFile -Force
    }
    Add-Content -Path $logFile -Value ('{0} {1}' -f (Get-Date -Format 's'), $Message) -Encoding UTF8
}

function Get-EffectiveMetric {
    param($Route)

    $ipInterface = Get-NetIPInterface -InterfaceIndex $Route.ifIndex -AddressFamily $Route.AddressFamily
    return [int]$Route.RouteMetric + [int]$ipInterface.InterfaceMetric
}

$tunnel = Get-NetAdapter -Name $config.TunnelName | Where-Object { $_.Status -eq 'Up' }
$tunnelIndex = -1
if ($tunnel) {
    $tunnelIndex = $tunnel.ifIndex
}

# 1. 實體上行：非隧道、有效 metric 最低的 IPv4 預設路由
$uplink = Get-NetRoute -AddressFamily IPv4 -DestinationPrefix '0.0.0.0/0' -PolicyStore ActiveStore |
    Where-Object { $_.ifIndex -ne $tunnelIndex -and $_.InterfaceAlias -ne $config.TunnelName } |
    Sort-Object { Get-EffectiveMetric $_ } |
    Select-Object -First 1

# 2. 追蹤中的實體 /1 路由：移除已不符合目前上行的項目（例如 PPPoE 重撥、切換 Wi-Fi）
$tracked = @()
if (Test-Path $trackFile) {
    # PowerShell 5.1 的 ConvertFrom-Json 會把整個陣列當成單一物件輸出，需先展開
    $parsed = Get-Content -Path $trackFile -Raw | ConvertFrom-Json
    $tracked = @(@($parsed) | Where-Object { $_ })
}

$kept = @()
foreach ($item in $tracked) {
    $match = $uplink -and ($item.IfIndex -eq $uplink.ifIndex) -and ($item.NextHop -eq $uplink.NextHop)
    if ($match) {
        $kept += $item
        continue
    }

    Remove-NetRoute -InterfaceIndex $item.IfIndex -DestinationPrefix $item.Prefix -NextHop $item.NextHop -PolicyStore ActiveStore -Confirm:$false
    Write-RouteLog ('移除舊的實體路由 {0} if={1} via {2}' -f $item.Prefix, $item.IfIndex, $item.NextHop)
}

# 3. 其他程式（例如全域 VPN）建立的 /1 路由：存在時不介入，避免破壞對方
$foreign = @(Get-NetRoute -AddressFamily IPv4 -PolicyStore ActiveStore | Where-Object {
    ($halfRoutes -contains $_.DestinationPrefix) -and ($_.ifIndex -ne $tunnelIndex) -and ($_.InterfaceAlias -ne $config.TunnelName)
} | Where-Object {
    $route = $_
    -not ($kept | Where-Object { $_.IfIndex -eq $route.ifIndex -and $_.Prefix -eq $route.DestinationPrefix })
} | Where-Object {
    $route = $_
    -not ($uplink -and $route.ifIndex -eq $uplink.ifIndex -and $route.NextHop -eq $uplink.NextHop -and $route.RouteMetric -eq $uplink.RouteMetric)
})

$physicalReady = $false
if ($uplink -and $foreign.Count -eq 0) {
    foreach ($prefix in $halfRoutes) {
        $exists = Get-NetRoute -InterfaceIndex $uplink.ifIndex -DestinationPrefix $prefix -PolicyStore ActiveStore
        if (-not $exists) {
            New-NetRoute -InterfaceIndex $uplink.ifIndex -DestinationPrefix $prefix -NextHop $uplink.NextHop -RouteMetric $uplink.RouteMetric -PolicyStore ActiveStore | Out-Null
            Write-RouteLog ('新增實體路由 {0} if={1}({2}) via {3}' -f $prefix, $uplink.ifIndex, $uplink.InterfaceAlias, $uplink.NextHop)
        }

        $already = $kept | Where-Object { $_.IfIndex -eq $uplink.ifIndex -and $_.Prefix -eq $prefix }
        if (-not $already) {
            $kept += [pscustomobject]@{
                IfIndex = $uplink.ifIndex
                Prefix = $prefix
                NextHop = $uplink.NextHop
            }
        }
    }

    $count = @(Get-NetRoute -InterfaceIndex $uplink.ifIndex -PolicyStore ActiveStore | Where-Object { $halfRoutes -contains $_.DestinationPrefix }).Count
    $physicalReady = ($count -eq $halfRoutes.Count)
}
elseif ($foreign.Count -gt 0) {
    Write-RouteLog '偵測到其他程式建立的 /1 路由（可能是全域 VPN），暫停 IPv4 隧道路由'
}

ConvertTo-Json -InputObject @($kept) | Set-Content -Path $trackFile -Encoding UTF8

# 4. 隧道路由
if ($tunnel) {
    foreach ($prefix in $halfRoutes) {
        $exists = Get-NetRoute -InterfaceIndex $tunnelIndex -DestinationPrefix $prefix -PolicyStore ActiveStore
        if ($physicalReady -and -not $exists) {
            New-NetRoute -InterfaceIndex $tunnelIndex -DestinationPrefix $prefix -NextHop $config.TunnelPeerV4 -RouteMetric $tunnelMetric -PolicyStore ActiveStore | Out-Null
            Write-RouteLog ('新增隧道路由 {0}' -f $prefix)
        }
        elseif (-not $physicalReady -and $exists) {
            Remove-NetRoute -InterfaceIndex $tunnelIndex -DestinationPrefix $prefix -PolicyStore ActiveStore -Confirm:$false
            Write-RouteLog ('實體路由不齊全，移除隧道路由 {0}' -f $prefix)
        }
    }

    if ($config.V6Enabled) {
        # 只有在實體網路本身有 IPv6 預設路由時才加入，避免改變其他程式的 IPv6 行為
        $nativeV6 = Get-NetRoute -AddressFamily IPv6 -DestinationPrefix '::/0' -PolicyStore ActiveStore | Where-Object { $_.ifIndex -ne $tunnelIndex }
        $tunnelV6 = Get-NetRoute -InterfaceIndex $tunnelIndex -DestinationPrefix '::/0' -PolicyStore ActiveStore
        if ($nativeV6 -and -not $tunnelV6) {
            New-NetRoute -InterfaceIndex $tunnelIndex -DestinationPrefix '::/0' -NextHop '::' -RouteMetric $tunnelMetric -PolicyStore ActiveStore | Out-Null
            Write-RouteLog '新增隧道路由 ::/0'
        }
        elseif (-not $nativeV6 -and $tunnelV6) {
            Remove-NetRoute -InterfaceIndex $tunnelIndex -DestinationPrefix '::/0' -PolicyStore ActiveStore -Confirm:$false
            Write-RouteLog '實體網路沒有 IPv6，移除隧道路由 ::/0'
        }
    }
}

exit 0
'@

#endregion

#region 共用函式

function Write-Log {
    param(
        [string]$Message,
        [string]$Level = 'INFO'
    )

    $line = '[{0}] {1}' -f $Level, $Message
    Write-Host $line
    if ($script:LogPath) {
        [IO.File]::AppendAllText($script:LogPath, $line + "`r`n", $Utf8NoBom)
    }
}

function Test-IsAdmin {
    $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function New-PrivateDirectory {
    param(
        [string]$Path,
        [switch]$IncludeCurrentUser
    )

    New-Item -ItemType Directory -Path $Path -Force | Out-Null
    # 移除繼承權限，只保留 SYSTEM、Administrators（以 SID 指定，避免語系差異）
    $grants = @('*S-1-5-18:(OI)(CI)F', '*S-1-5-32-544:(OI)(CI)F')
    if ($IncludeCurrentUser) {
        $grants += ('*{0}:(OI)(CI)F' -f [Security.Principal.WindowsIdentity]::GetCurrent().User.Value)
    }
    $icaclsArgs = @($Path, '/inheritance:r', '/grant:r') + $grants
    & icacls.exe @icaclsArgs | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw "設定目錄權限失敗：$Path"
    }
}

function Write-TextFile {
    param(
        [string]$Path,
        [string]$Content,
        [System.Text.Encoding]$Encoding = $Utf8NoBom,
        [switch]$Lf
    )

    if ($Lf) {
        $Content = $Content -replace "`r`n", "`n"
    }
    [IO.File]::WriteAllText($Path, $Content, $Encoding)
}

function Save-State {
    param($State)

    Write-TextFile -Path $StateFile -Content (ConvertTo-Json -InputObject $State -Depth 6)
}

function Read-State {
    if (-not (Test-Path $StateFile)) {
        return $null
    }
    $state = Get-Content -Path $StateFile -Raw -Encoding UTF8 | ConvertFrom-Json
    # 轉成 Hashtable，方便更新與存回
    $table = [ordered]@{}
    foreach ($property in $state.PSObject.Properties) {
        $table[$property.Name] = $property.Value
    }
    return $table
}

function Get-PhysicalUplink {
    param([string]$ExcludeAlias)

    $routes = @(Get-NetRoute -AddressFamily IPv4 -DestinationPrefix '0.0.0.0/0' -PolicyStore ActiveStore -ErrorAction SilentlyContinue |
        Where-Object { $_.InterfaceAlias -ne $ExcludeAlias })
    if ($routes.Count -eq 0) {
        return $null
    }

    $best = $routes | Sort-Object {
        $ipInterface = Get-NetIPInterface -InterfaceIndex $_.ifIndex -AddressFamily IPv4
        [int]$_.RouteMetric + [int]$ipInterface.InterfaceMetric
    } | Select-Object -First 1

    $ipInterface = Get-NetIPInterface -InterfaceIndex $best.ifIndex -AddressFamily IPv4
    $address = Get-NetIPAddress -InterfaceIndex $best.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue | Select-Object -First 1
    $adapter = Get-NetAdapter -InterfaceIndex $best.ifIndex -ErrorAction SilentlyContinue
    $kind = 'PPP / 撥號連線（PPPoE 等）'
    if ($adapter) {
        $kind = $adapter.InterfaceDescription
    }
    $hasIPv6 = [bool](Get-NetRoute -AddressFamily IPv6 -DestinationPrefix '::/0' -PolicyStore ActiveStore -ErrorAction SilentlyContinue |
        Where-Object { $_.InterfaceAlias -ne $ExcludeAlias })

    $addressText = ''
    if ($address) {
        $addressText = $address.IPAddress
    }

    return [pscustomobject]@{
        IfIndex = $best.ifIndex
        Alias = $best.InterfaceAlias
        NextHop = $best.NextHop
        Mtu = [int]$ipInterface.NlMtu
        Address = $addressText
        Kind = $kind
        HasIPv6 = $hasIPv6
    }
}

function Get-QtInterfaceName {
    param([string]$Alias)

    if (-not ('BtRelayNative' -as [type])) {
        Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
using System.Text;

public static class BtRelayNative
{
    [DllImport("iphlpapi.dll", CharSet = CharSet.Unicode)]
    public static extern int ConvertInterfaceLuidToNameW(ref ulong luid, StringBuilder name, int length);
}
"@
    }

    $adapter = Get-NetAdapter -Name $Alias -ErrorAction Stop
    [UInt64]$luid = $adapter.NetLuid
    $buffer = New-Object System.Text.StringBuilder 257
    $result = [BtRelayNative]::ConvertInterfaceLuidToNameW([ref]$luid, $buffer, 257)
    if ($result -ne 0) {
        throw "無法取得介面 $Alias 的系統名稱（錯誤碼 $result）"
    }
    return $buffer.ToString()
}

#endregion

#region SSH

function Initialize-Ssh {
    param([string]$Password)

    if (-not (Get-Command ssh.exe -ErrorAction SilentlyContinue)) {
        throw '找不到 ssh.exe，請在「選用功能」安裝 OpenSSH 用戶端'
    }

    # 暫存目錄放在 C:\ProgramData\BtRelay 底下：路徑無空白，且只有系統管理員可讀
    $script:SshTempDir = Join-Path $InstallDir ('tmp-' + [guid]::NewGuid().ToString('N'))
    New-PrivateDirectory -Path $script:SshTempDir

    # 使用專用 known_hosts，不修改使用者的 ~/.ssh/known_hosts
    $script:SshOptions = @(
        '-o', "UserKnownHostsFile=$KnownHostsFile",
        '-o', 'StrictHostKeyChecking=accept-new',
        '-o', 'ConnectTimeout=15',
        '-o', 'ServerAliveInterval=15',
        '-o', 'LogLevel=ERROR'
    )

    if ($Password) {
        $passwordFile = Join-Path $script:SshTempDir 'pw.txt'
        $askPassFile = Join-Path $script:SshTempDir 'askpass.cmd'
        [IO.File]::WriteAllText($passwordFile, $Password, $Utf8NoBom)
        [IO.File]::WriteAllText($askPassFile, ('@type "{0}"' -f $passwordFile) + "`r`n", [Text.Encoding]::ASCII)
        $env:SSH_ASKPASS = $askPassFile
        $env:SSH_ASKPASS_REQUIRE = 'force'
        $env:DISPLAY = 'btrelay'
        $script:SshOptions += @('-o', 'NumberOfPasswordPrompts=1')
    }
    else {
        $script:SshOptions += @('-o', 'BatchMode=yes')
    }
}

function Clear-Ssh {
    Remove-Item Env:SSH_ASKPASS -ErrorAction SilentlyContinue
    Remove-Item Env:SSH_ASKPASS_REQUIRE -ErrorAction SilentlyContinue
    Remove-Item Env:DISPLAY -ErrorAction SilentlyContinue
    if ($script:SshTempDir -and (Test-Path $script:SshTempDir)) {
        Remove-Item -Path $script:SshTempDir -Recurse -Force -ErrorAction SilentlyContinue
    }
    $script:SshTempDir = $null
}

function Invoke-RelayScript {
    param(
        [string]$HostName,
        [string]$User,
        [int]$Port,
        [string]$Arguments
    )

    $ErrorActionPreference = 'Continue'
    $localScript = Join-Path $script:SshTempDir 'relay.sh'
    Write-TextFile -Path $localScript -Content $RelayScript -Lf
    $remoteScript = '/tmp/btrelay-{0}.sh' -f [guid]::NewGuid().ToString('N')
    $target = '{0}@{1}' -f $User, $HostName
    $scpHost = $HostName
    if ($HostName.Contains(':')) {
        $scpHost = '[{0}]' -f $HostName
    }

    $scpArgs = $script:SshOptions + @('-q', '-P', "$Port", $localScript, ('{0}@{1}:{2}' -f $User, $scpHost, $remoteScript))
    $scpOutput = & scp.exe @scpArgs 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw ('上傳中轉機腳本失敗：{0}' -f (($scpOutput | ForEach-Object { "$_" }) -join ' '))
    }

    $sudo = ''
    if ($User -ne 'root') {
        $sudo = 'sudo -n '
    }
    $remoteCommand = '{0}bash {1} {2}; rc=$?; rm -f {1}; exit $rc' -f $sudo, $remoteScript, $Arguments
    $sshArgs = $script:SshOptions + @('-p', "$Port", $target, $remoteCommand)
    $output = @(& ssh.exe @sshArgs 2>&1 | ForEach-Object { "$_" })
    $exitCode = $LASTEXITCODE

    $values = @{}
    foreach ($line in $output) {
        if ($line -match '^([A-Z0-9_]+)=(.*)$') {
            $values[$Matches[1]] = $Matches[2]
        }
        else {
            Write-Log ('中轉機：{0}' -f $line)
        }
    }

    if ($exitCode -ne 0) {
        throw ('中轉機腳本失敗（exit {0}）' -f $exitCode)
    }
    return $values
}

#endregion

#region qBittorrent

function Wait-QBittorrentClosed {
    param([int]$TimeoutSeconds)

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $notified = $false
    while (Get-Process -Name qbittorrent -ErrorAction SilentlyContinue) {
        if (-not $notified) {
            Write-Log ('qBittorrent 正在執行，請從系統匣完全結束 qBittorrent（最多等待 {0} 秒）' -f $TimeoutSeconds) 'WAIT'
            $notified = $true
        }
        if ((Get-Date) -gt $deadline) {
            return $false
        }
        Start-Sleep -Seconds 2
    }
    return $true
}

function Read-IniDocument {
    param([string]$Path)

    $raw = [IO.File]::ReadAllText($Path, [Text.Encoding]::UTF8)
    $newline = "`n"
    if ($raw.Contains("`r`n")) {
        $newline = "`r`n"
    }
    $lines = New-Object System.Collections.Generic.List[string]
    foreach ($line in ($raw -split "`r?`n")) {
        $lines.Add($line)
    }
    # 移除結尾換行造成的空項目，寫回時再補上
    while ($lines.Count -gt 0 -and $lines[$lines.Count - 1] -eq '') {
        $lines.RemoveAt($lines.Count - 1)
    }
    return [pscustomobject]@{
        Lines = $lines
        Newline = $newline
    }
}

function Save-IniDocument {
    param(
        $Document,
        [string]$Path
    )

    $text = ($Document.Lines -join $Document.Newline) + $Document.Newline
    [IO.File]::WriteAllText($Path, $text, $Utf8NoBom)
}

function Find-IniSection {
    param(
        $Document,
        [string]$Section
    )

    $start = -1
    $end = $Document.Lines.Count
    for ($i = 0; $i -lt $Document.Lines.Count; $i++) {
        $trimmed = $Document.Lines[$i].Trim()
        if ($start -lt 0) {
            if ($trimmed -eq "[$Section]") {
                $start = $i
            }
            continue
        }
        if ($trimmed.StartsWith('[') -and $trimmed.EndsWith(']')) {
            $end = $i
            break
        }
    }
    return [pscustomobject]@{
        Start = $start
        End = $end
    }
}

function Get-IniEntry {
    param(
        $Document,
        [string]$Section,
        [string]$Key
    )

    $range = Find-IniSection -Document $Document -Section $Section
    if ($range.Start -ge 0) {
        for ($i = $range.Start + 1; $i -lt $range.End; $i++) {
            if ($Document.Lines[$i].StartsWith("$Key=")) {
                return [pscustomobject]@{
                    Exists = $true
                    Value = $Document.Lines[$i].Substring($Key.Length + 1)
                }
            }
        }
    }
    return [pscustomobject]@{
        Exists = $false
        Value = $null
    }
}

function Set-IniEntry {
    param(
        $Document,
        [string]$Section,
        [string]$Key,
        [string]$Value,
        [switch]$Remove
    )

    $range = Find-IniSection -Document $Document -Section $Section
    if ($range.Start -ge 0) {
        for ($i = $range.Start + 1; $i -lt $range.End; $i++) {
            if ($Document.Lines[$i].StartsWith("$Key=")) {
                if ($Remove) {
                    $Document.Lines.RemoveAt($i)
                }
                else {
                    $Document.Lines[$i] = "$Key=$Value"
                }
                return
            }
        }
    }

    if ($Remove) {
        return
    }

    if ($range.Start -lt 0) {
        if ($Document.Lines.Count -gt 0) {
            $Document.Lines.Add('')
        }
        $Document.Lines.Add("[$Section]")
        $Document.Lines.Add("$Key=$Value")
        return
    }

    # 插入在區段最後一個非空白行之後
    $insertAt = $range.End
    while ($insertAt - 1 -gt $range.Start -and $Document.Lines[$insertAt - 1].Trim() -eq '') {
        $insertAt--
    }
    $Document.Lines.Insert($insertAt, "$Key=$Value")
}

function Set-QBittorrentConfig {
    param($State)

    if (-not (Test-Path $QBittorrentIni)) {
        Write-Log "找不到 qBittorrent 設定檔：$QBittorrentIni，略過（請先啟動並關閉 qBittorrent 一次）" 'WARN'
        return
    }
    if (-not (Wait-QBittorrentClosed -TimeoutSeconds $QBittorrentWaitSeconds)) {
        Write-Log 'qBittorrent 未結束，略過設定。結束後執行 -Action Uninstall 再重新 Install，或手動設定網路介面' 'WARN'
        return
    }

    $qtName = Get-QtInterfaceName -Alias $State.TunnelName
    $changes = @(
        @{ Section = 'BitTorrent'; Key = 'Session\Port'; Value = "$($State.QbPort)" },
        @{ Section = 'BitTorrent'; Key = 'Session\SSL\Port'; Value = "$($State.QbPort + 1)" },
        @{ Section = 'BitTorrent'; Key = 'Session\Interface'; Value = $qtName },
        @{ Section = 'BitTorrent'; Key = 'Session\InterfaceName'; Value = $State.TunnelName },
        @{ Section = 'BitTorrent'; Key = 'Session\InterfaceAddress'; Value = '' },
        @{ Section = 'Network'; Key = 'PortForwardingEnabled'; Value = 'false' }
    )

    $document = Read-IniDocument -Path $QBittorrentIni
    $original = @()
    foreach ($change in $changes) {
        $entry = Get-IniEntry -Document $document -Section $change.Section -Key $change.Key
        $original += [ordered]@{
            Section = $change.Section
            Key = $change.Key
            Existed = $entry.Exists
            Value = $entry.Value
        }
        Set-IniEntry -Document $document -Section $change.Section -Key $change.Key -Value $change.Value
    }

    Save-IniDocument -Document $document -Path $QBittorrentIni
    $State.QbIni = $QBittorrentIni
    $State.QbOriginal = $original
    $State.QbConfigured = $true
    Save-State -State $State
    Write-Log ('qBittorrent：網路介面 {0}（{1}）、監聽埠 {2}、關閉 UPnP / NAT-PMP' -f $State.TunnelName, $qtName, $State.QbPort)
}

function Restore-QBittorrentConfig {
    param($State)

    if (-not $State.QbConfigured) {
        return $true
    }
    if (-not (Test-Path $State.QbIni)) {
        Write-Log "qBittorrent 設定檔已不存在：$($State.QbIni)，略過還原" 'WARN'
        return $true
    }
    if (-not (Wait-QBittorrentClosed -TimeoutSeconds $QBittorrentWaitSeconds)) {
        Write-Log 'qBittorrent 未結束，無法還原設定' 'WARN'
        return $false
    }

    $document = Read-IniDocument -Path $State.QbIni
    foreach ($entry in @($State.QbOriginal)) {
        if ($entry.Existed) {
            Set-IniEntry -Document $document -Section $entry.Section -Key $entry.Key -Value $entry.Value
        }
        else {
            Set-IniEntry -Document $document -Section $entry.Section -Key $entry.Key -Remove
        }
    }
    Save-IniDocument -Document $document -Path $State.QbIni
    Write-Log 'qBittorrent 設定已還原為安裝前的值'
    return $true
}

#endregion

#region WireGuard

function Get-WireGuardExe {
    return Join-Path $env:ProgramFiles 'WireGuard\wireguard.exe'
}

function Install-WireGuardIfMissing {
    $wireguardExe = Get-WireGuardExe
    if (Test-Path $wireguardExe) {
        Write-Log 'WireGuard 已安裝'
        return $false
    }

    Write-Log '安裝 WireGuard for Windows'
    $ErrorActionPreference = 'Continue'
    if (Get-Command winget.exe -ErrorAction SilentlyContinue) {
        & winget.exe install --id WireGuard.WireGuard -e --silent --accept-package-agreements --accept-source-agreements --disable-interactivity | Out-Null
    }
    if (-not (Test-Path $wireguardExe)) {
        $installer = Join-Path $script:SshTempDir 'wireguard-installer.exe'
        Invoke-WebRequest -Uri 'https://download.wireguard.com/windows-client/wireguard-installer.exe' -OutFile $installer -UseBasicParsing
        Start-Process -FilePath $installer -Wait
        Remove-Item -Path $installer -Force -ErrorAction SilentlyContinue
    }
    if (-not (Test-Path $wireguardExe)) {
        throw 'WireGuard 安裝失敗'
    }
    return $true
}

function Uninstall-WireGuard {
    $otherServices = @(Get-Service -Name 'WireGuardTunnel$*' -ErrorAction SilentlyContinue)
    $configDir = Join-Path $env:ProgramFiles 'WireGuard\Data\Configurations'
    $otherConfigs = @(Get-ChildItem -Path $configDir -ErrorAction SilentlyContinue)
    if ($otherServices.Count -gt 0 -or $otherConfigs.Count -gt 0) {
        Write-Log 'WireGuard 內還有其他隧道設定，保留 WireGuard 程式' 'WARN'
        return
    }

    $entry = Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*' -ErrorAction SilentlyContinue |
        Where-Object { $_.PSObject.Properties['DisplayName'] -and $_.DisplayName -eq 'WireGuard' } |
        Select-Object -First 1
    Get-Process -Name wireguard -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    if ($entry -and $entry.PSChildName -match '^\{[0-9A-Fa-f-]+\}$') {
        $process = Start-Process -FilePath msiexec.exe -ArgumentList ('/x {0} /qn /norestart' -f $entry.PSChildName) -Wait -PassThru
        Write-Log ('WireGuard 已解除安裝（msiexec exit {0}）' -f $process.ExitCode)
    }
    Remove-Item -Path (Join-Path $env:ProgramFiles 'WireGuard') -Recurse -Force -ErrorAction SilentlyContinue
}

#endregion

#region 動作：Install

function Invoke-Install {
    if (-not $RelayHost) {
        throw '請以 -RelayHost 指定中轉機'
    }
    if (Test-Path $StateFile) {
        throw "已經安裝過（$StateFile）。如需重新安裝，請先執行 -Action Uninstall"
    }
    if ($WgPort -ge $PortRangeStart -and $WgPort -le $PortRangeEnd) {
        throw "WireGuard 埠 $WgPort 不可落在轉送範圍 $PortRangeStart-$PortRangeEnd 內"
    }
    if ($QbPort -lt $PortRangeStart -or ($QbPort + 1) -gt $PortRangeEnd) {
        throw "qBittorrent 埠 $QbPort（含 SSL 埠 $($QbPort + 1)）必須落在 $PortRangeStart-$PortRangeEnd 內"
    }

    # 1. 偵測實體上行介面
    $uplink = Get-PhysicalUplink -ExcludeAlias $TunnelName
    if (-not $uplink) {
        throw '找不到 IPv4 預設路由，請確認網路已連線'
    }
    $tunnelMtu = [Math]::Min(1420, $uplink.Mtu - 80)
    Write-Log ('實體上行介面：{0}（{1}），IPv4 {2}，閘道 {3}，MTU {4}，IPv6 {5}' -f $uplink.Alias, $uplink.Kind, $uplink.Address, $uplink.NextHop, $uplink.Mtu, $(if ($uplink.HasIPv6) { '有' } else { '無' }))
    Write-Log ('隧道 MTU：{0}' -f $tunnelMtu)

    $conflict = Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object { $_.IPAddress -like "$TunnelV4Prefix.*" }
    if ($conflict) {
        throw "隧道網段 $TunnelV4Prefix.0/30 與現有位址衝突（$($conflict[0].InterfaceAlias)），請以 -TunnelV4Prefix 指定其他網段"
    }

    New-PrivateDirectory -Path $InstallDir
    $state = [ordered]@{
        Version = 1
        InstalledAt = (Get-Date -Format 's')
        TunnelName = $TunnelName
        TunnelPeerV4 = "$TunnelV4Prefix.1"
        TunnelLocalV4 = "$TunnelV4Prefix.2"
        TunnelLocalV6 = "${TunnelV6Prefix}2"
        TunnelMtu = $tunnelMtu
        RelayHost = $RelayHost
        RelayUser = $RelayUser
        RelaySshPort = $RelaySshPort
        WgPort = $WgPort
        PortRangeStart = $PortRangeStart
        PortRangeEnd = $PortRangeEnd
        QbPort = $QbPort
        V6Enabled = $false
        RelayV4 = ''
        RelayV6 = ''
        V6Mode = 'none'
        WireGuardInstalledByUs = $false
        RelayInstalled = $false
        RegistryChanged = $false
        RegistryKeyExisted = $false
        RegistryPrevValue = $null
        ServiceInstalled = $false
        TaskInstalled = $false
        QbConfigured = $false
        QbIni = ''
        QbOriginal = @()
    }
    Save-State -State $state

    Initialize-Ssh -Password $script:Password

    # 2. WireGuard
    $state.WireGuardInstalledByUs = Install-WireGuardIfMissing
    Save-State -State $state

    # 3. 電腦端金鑰
    $wgExe = Join-Path $env:ProgramFiles 'WireGuard\wg.exe'
    $privateKey = (& $wgExe genkey | Out-String).Trim()
    $keyFile = Join-Path $script:SshTempDir 'pc.key'
    [IO.File]::WriteAllText($keyFile, $privateKey, [Text.Encoding]::ASCII)
    $publicKey = (& cmd.exe /c ('"{0}" pubkey < "{1}"' -f $wgExe, $keyFile) | Out-String).Trim()
    Remove-Item -Path $keyFile -Force
    if ($publicKey.Length -ne 44) {
        throw '產生 WireGuard 金鑰失敗'
    }

    # 4. 中轉機
    Write-Log "設定中轉機 $RelayUser@${RelayHost}:$RelaySshPort"
    $relayArgs = "install --pc-pub '$publicKey' --wg-port $WgPort --range-start $PortRangeStart --range-end $PortRangeEnd --v4p '$TunnelV4Prefix' --v6p '$TunnelV6Prefix' --mtu $tunnelMtu"
    if ($RelayIPv6) {
        $relayArgs += " --relay-v6 '$RelayIPv6'"
    }
    $state.RelayInstalled = $true
    Save-State -State $state
    $relay = Invoke-RelayScript -HostName $RelayHost -User $RelayUser -Port $RelaySshPort -Arguments $relayArgs
    $state.RelayV4 = $relay['RELAY_V4']
    $state.RelayV6 = $relay['RELAY_V6']
    $state.V6Mode = $relay['V6_MODE']
    $state.V6Enabled = ($relay['V6_MODE'] -ne 'none')
    Save-State -State $state
    Write-Log ('中轉機：對外介面 {0}，IPv4 {1}，IPv6 {2}（模式 {3}）' -f $relay['WAN_IF'], $state.RelayV4, $state.RelayV6, $state.V6Mode)
    if ($relay['V6_OK'] -eq 'no') {
        Write-Log '中轉機的 IPv6 位址無法連外。若使用 -RelayIPv6，請確認已在服務商面板指派該位址' 'WARN'
    }

    # 5. 隧道設定與路由腳本
    $endpointHost = $RelayHost
    if ($RelayHost.Contains(':')) {
        $endpointHost = "[$RelayHost]"
    }
    $address = "$($state.TunnelLocalV4)/30"
    $allowed = '0.0.0.0/1, 128.0.0.0/1'
    if ($state.V6Enabled) {
        $address += ", $($state.TunnelLocalV6)/64"
        $allowed += ', ::/1, 8000::/1'
    }
    $confPath = Join-Path $InstallDir "$TunnelName.conf"
    # Table = off：不自動加路由；AllowedIPs 拆成 /1：避免 WireGuard 對單一 /0 啟用 kill switch
    $conf = @(
        '[Interface]',
        "PrivateKey = $privateKey",
        "Address = $address",
        "MTU = $tunnelMtu",
        'Table = off',
        ('PostUp = powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}"' -f $RoutesScriptFile),
        '',
        '[Peer]',
        "PublicKey = $($relay['RELAY_PUB'])",
        "Endpoint = ${endpointHost}:$WgPort",
        "AllowedIPs = $allowed",
        'PersistentKeepalive = 25'
    ) -join "`r`n"
    Write-TextFile -Path $confPath -Content ($conf + "`r`n")
    Write-TextFile -Path $RoutesScriptFile -Content $RoutesScript -Encoding $Utf8Bom

    # 6. 登錄檔：允許 PostUp 腳本
    $regPath = 'HKLM:\SOFTWARE\WireGuard'
    $state.RegistryKeyExisted = Test-Path $regPath
    if ($state.RegistryKeyExisted) {
        $previous = Get-ItemProperty -Path $regPath -Name DangerousScriptExecution -ErrorAction SilentlyContinue
        if ($previous) {
            $state.RegistryPrevValue = $previous.DangerousScriptExecution
        }
    }
    & reg.exe add 'HKLM\SOFTWARE\WireGuard' /v DangerousScriptExecution /t REG_DWORD /d 1 /f | Out-Null
    $state.RegistryChanged = $true
    Save-State -State $state

    # 7. 隧道服務
    $wireguardExe = Get-WireGuardExe
    & $wireguardExe /installtunnelservice $confPath
    $state.ServiceInstalled = $true
    Save-State -State $state
    $serviceName = 'WireGuardTunnel$' + $TunnelName
    $deadline = (Get-Date).AddSeconds(30)
    do {
        Start-Sleep -Seconds 2
        $service = Get-Service -Name $serviceName -ErrorAction SilentlyContinue
        $adapter = Get-NetAdapter -Name $TunnelName -ErrorAction SilentlyContinue
    } while ((-not $service -or $service.Status -ne 'Running' -or -not $adapter) -and (Get-Date) -lt $deadline)
    if (-not $service -or $service.Status -ne 'Running') {
        throw "隧道服務 $serviceName 未啟動，請執行 wireguard.exe /dumplog 查看原因"
    }
    Write-Log "隧道服務 $serviceName 已啟動"

    # 8. 排程工作：開機、每分鐘、網路連線 / 中斷事件時維護路由
    $taskXml = @"
<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.4" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo>
    <Description>BtRelay：維護實體介面與隧道的 /1 路由</Description>
  </RegistrationInfo>
  <Triggers>
    <BootTrigger>
      <Enabled>true</Enabled>
    </BootTrigger>
    <TimeTrigger>
      <Repetition>
        <Interval>PT1M</Interval>
        <StopAtDurationEnd>false</StopAtDurationEnd>
      </Repetition>
      <StartBoundary>2020-01-01T00:00:00</StartBoundary>
      <Enabled>true</Enabled>
    </TimeTrigger>
    <EventTrigger>
      <Enabled>true</Enabled>
      <Subscription>&lt;QueryList&gt;&lt;Query Id="0" Path="Microsoft-Windows-NetworkProfile/Operational"&gt;&lt;Select Path="Microsoft-Windows-NetworkProfile/Operational"&gt;*[System[(EventID=10000 or EventID=10001)]]&lt;/Select&gt;&lt;/Query&gt;&lt;/QueryList&gt;</Subscription>
    </EventTrigger>
  </Triggers>
  <Principals>
    <Principal id="Author">
      <UserId>S-1-5-18</UserId>
      <RunLevel>HighestAvailable</RunLevel>
    </Principal>
  </Principals>
  <Settings>
    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <StartWhenAvailable>true</StartWhenAvailable>
    <AllowStartOnDemand>true</AllowStartOnDemand>
    <Enabled>true</Enabled>
    <ExecutionTimeLimit>PT1M</ExecutionTimeLimit>
    <Priority>7</Priority>
  </Settings>
  <Actions Context="Author">
    <Exec>
      <Command>powershell.exe</Command>
      <Arguments>-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File "$RoutesScriptFile"</Arguments>
    </Exec>
  </Actions>
</Task>
"@
    $taskFile = Join-Path $script:SshTempDir 'task.xml'
    Write-TextFile -Path $taskFile -Content $taskXml -Encoding ([Text.Encoding]::Unicode)
    & schtasks.exe /Create /TN $TaskName /XML $taskFile /F | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw "建立排程工作 $TaskName 失敗"
    }
    $state.TaskInstalled = $true
    Save-State -State $state

    # 立即執行一次路由維護並確認
    & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $RoutesScriptFile
    $tunnelRoutes = @(Get-NetRoute -InterfaceAlias $TunnelName -AddressFamily IPv4 -PolicyStore ActiveStore -ErrorAction SilentlyContinue |
        Where-Object { $_.DestinationPrefix -in @('0.0.0.0/1', '128.0.0.0/1') })
    if ($tunnelRoutes.Count -ne 2) {
        Write-Log '隧道 /1 路由未建立，請查看 C:\ProgramData\BtRelay\routes.log' 'WARN'
    }
    else {
        Write-Log '路由已建立：一般流量走實體網路，綁定隧道位址的流量走中轉機'
    }

    # 9. qBittorrent
    if ($SkipQBittorrent) {
        Write-Log '依參數略過 qBittorrent 設定'
    }
    else {
        Set-QBittorrentConfig -State $state
    }

    Write-Log '安裝完成。可執行 -Action Test 驗證（啟動 qBittorrent 後可一併驗證傳入連線與洩漏）'
}

#endregion

#region 動作：Uninstall

function Invoke-Uninstall {
    $state = Read-State
    if (-not $state) {
        Write-Log '找不到安裝紀錄，未安裝或已移除'
        return
    }
    $pending = @()

    # 1. qBittorrent 設定
    if (Restore-QBittorrentConfig -State $state) {
        $state.QbConfigured = $false
        Save-State -State $state
    }
    else {
        $pending += 'qBittorrent 設定還原'
    }

    # 2. 排程工作
    if ($state.TaskInstalled) {
        & schtasks.exe /Delete /TN $TaskName /F 2>$null | Out-Null
        $state.TaskInstalled = $false
        Save-State -State $state
        Write-Log "已刪除排程工作 $TaskName"
    }

    # 3. 隧道服務
    $serviceName = 'WireGuardTunnel$' + $state.TunnelName
    if (Get-Service -Name $serviceName -ErrorAction SilentlyContinue) {
        $wireguardExe = Get-WireGuardExe
        if (Test-Path $wireguardExe) {
            & $wireguardExe /uninstalltunnelservice $state.TunnelName
        }
        $deadline = (Get-Date).AddSeconds(20)
        while ((Get-Service -Name $serviceName -ErrorAction SilentlyContinue) -and (Get-Date) -lt $deadline) {
            Start-Sleep -Seconds 1
        }
        Write-Log "已移除隧道服務 $serviceName"
    }
    $state.ServiceInstalled = $false
    Save-State -State $state

    # 4. 實體介面上的 /1 路由
    $trackFile = Join-Path $InstallDir 'routes-state.json'
    if (Test-Path $trackFile) {
        # PowerShell 5.1 的 ConvertFrom-Json 會把整個陣列當成單一物件輸出，需先展開
        $parsed = Get-Content -Path $trackFile -Raw | ConvertFrom-Json
        $tracked = @(@($parsed) | Where-Object { $_ })
        foreach ($item in $tracked) {
            Remove-NetRoute -InterfaceIndex $item.IfIndex -DestinationPrefix $item.Prefix -NextHop $item.NextHop -PolicyStore ActiveStore -Confirm:$false -ErrorAction SilentlyContinue
            Write-Log ('已移除路由 {0} if={1} via {2}' -f $item.Prefix, $item.IfIndex, $item.NextHop)
        }
        Remove-Item -Path $trackFile -Force
    }

    # 5. 中轉機
    if ($state.RelayInstalled) {
        if ($SkipRelay) {
            Write-Log '依參數略過中轉機清理' 'WARN'
            $state.RelayInstalled = $false
            Save-State -State $state
        }
        else {
            try {
                Initialize-Ssh -Password $script:Password
                $result = Invoke-RelayScript -HostName $state.RelayHost -User $state.RelayUser -Port $state.RelaySshPort -Arguments 'uninstall'
                Write-Log ('中轉機清理結果：{0}' -f $result['RESULT'])
                $state.RelayInstalled = $false
                Save-State -State $state
            }
            catch {
                Write-Log ('中轉機清理失敗：{0}' -f $_.Exception.Message) 'WARN'
                $pending += '中轉機清理（需要 -RelayPassword 或 SSH 金鑰；中轉機已不存在時可加 -SkipRelay）'
            }
            finally {
                Clear-Ssh
            }
        }
    }

    # 6. 登錄檔
    if ($state.RegistryChanged) {
        $regPath = 'HKLM:\SOFTWARE\WireGuard'
        if ($null -ne $state.RegistryPrevValue) {
            Set-ItemProperty -Path $regPath -Name DangerousScriptExecution -Value $state.RegistryPrevValue -Type DWord
        }
        else {
            Remove-ItemProperty -Path $regPath -Name DangerousScriptExecution -ErrorAction SilentlyContinue
            if (-not $state.RegistryKeyExisted) {
                $remaining = Get-Item -Path $regPath -ErrorAction SilentlyContinue
                if ($remaining -and $remaining.ValueCount -eq 0 -and $remaining.SubKeyCount -eq 0) {
                    Remove-Item -Path $regPath -Force
                }
            }
        }
        $state.RegistryChanged = $false
        Save-State -State $state
        Write-Log '已還原登錄檔機碼 HKLM\SOFTWARE\WireGuard'
    }

    # 7. WireGuard 程式（僅限由本腳本安裝者）
    if ($state.WireGuardInstalledByUs -and -not $KeepWireGuard) {
        Uninstall-WireGuard
        $state.WireGuardInstalledByUs = $false
        Save-State -State $state
    }

    # 8. 安裝目錄（含隧道設定、私鑰、known_hosts、紀錄檔）
    if ($pending.Count -eq 0) {
        Remove-Item -Path $InstallDir -Recurse -Force
        Write-Log "已刪除 $InstallDir"
        if (@(Get-OtherBtRelayProcess).Count -eq 0) {
            Remove-BtRelayTempFiles | Out-Null
        }
        Write-Log '完整移除完成'
    }
    else {
        Write-Log ('以下項目尚未完成：{0}。處理後再執行一次 -Action Uninstall' -f ($pending -join '；')) 'WARN'
    }
}

#endregion

#region 動作：Cleanup

# 取得其他正在執行的 BtRelay.ps1（排除自己，以及自動提升權限前等待輸出的父程序）
function Get-OtherBtRelayProcess {
    $excluded = @($PID)
    $self = Get-CimInstance -ClassName Win32_Process -Filter "ProcessId = $PID" -ErrorAction SilentlyContinue
    if ($self) {
        $excluded += [int]$self.ParentProcessId
    }
    $others = Get-CimInstance -ClassName Win32_Process -Filter "Name = 'powershell.exe' OR Name = 'pwsh.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $excluded -notcontains [int]$_.ProcessId -and $_.CommandLine -and $_.CommandLine -match 'BtRelay\.ps1' }
    return @($others)
}

# 刪除中斷執行時留下的暫存檔，回傳刪除的項目數
#   %TEMP%\BtRelay-<guid>.log：自動提升權限的輸出紀錄
#   %TEMP%\BtRelay-<guid>\：自動提升權限時傳遞中轉機密碼的目錄
#   C:\ProgramData\BtRelay\tmp-<guid>\：SSH 暫存目錄（含密碼與 askpass）
function Remove-BtRelayTempFiles {
    $activeLog = ''
    if ($script:LogPath) {
        $activeLog = Split-Path -Leaf $script:LogPath
    }
    $targets = @(Get-ChildItem -Path $env:TEMP -Force -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match '^BtRelay-[0-9a-f]{32}(\.log)?$' -and $_.Name -ne $activeLog })
    if (Test-Path $InstallDir) {
        $targets += @(Get-ChildItem -Path $InstallDir -Directory -Force -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -match '^tmp-[0-9a-f]{32}$' -and $_.FullName -ne $script:SshTempDir })
    }

    $count = 0
    foreach ($item in $targets) {
        Remove-Item -LiteralPath $item.FullName -Recurse -Force -ErrorAction SilentlyContinue
        if (Test-Path -LiteralPath $item.FullName) {
            Write-Log ('無法刪除暫存項目 {0}' -f $item.FullName) 'WARN'
        }
        else {
            Write-Log ('已刪除暫存項目 {0}' -f $item.FullName)
            $count++
        }
    }
    return $count
}

function Invoke-Cleanup {
    $others = @(Get-OtherBtRelayProcess)
    if ($others.Count -gt 0) {
        throw ('另有 BtRelay.ps1 正在執行（PID {0}），請等它結束再清除' -f (($others | ForEach-Object { $_.ProcessId }) -join ', '))
    }

    $removed = Remove-BtRelayTempFiles

    if (Test-Path $StateFile) {
        Write-Log "目前為已安裝狀態，保留 $InstallDir；要完整移除請執行 -Action Uninstall"
        Write-Log ('清除完成，共刪除 {0} 個暫存項目' -f $removed)
        return
    }
    if (-not (Test-Path $InstallDir)) {
        if ($removed -eq 0) {
            Write-Log '沒有需要清除的殘留'
        }
        else {
            Write-Log ('清除完成，共刪除 {0} 個暫存項目' -f $removed)
        }
        return
    }

    # 沒有安裝紀錄但目錄還在：安裝或移除中斷留下的殘留
    Write-Log "找到沒有安裝紀錄的殘留目錄 $InstallDir，清除相關元件"

    # 1. 排程工作
    & schtasks.exe /Query /TN $TaskName 2>$null | Out-Null
    if ($LASTEXITCODE -eq 0) {
        & schtasks.exe /Delete /TN $TaskName /F 2>$null | Out-Null
        Write-Log "已刪除排程工作 $TaskName"
    }

    # 2. 設定檔位於安裝目錄的隧道服務
    $services = @(Get-Service -Name 'WireGuardTunnel$*' -ErrorAction SilentlyContinue)
    foreach ($service in $services) {
        $regPath = 'HKLM:\SYSTEM\CurrentControlSet\Services\{0}' -f $service.Name
        $serviceProps = Get-ItemProperty -LiteralPath $regPath -ErrorAction SilentlyContinue
        $imagePath = ''
        if ($serviceProps -and $serviceProps.PSObject.Properties['ImagePath']) {
            $imagePath = [string]$serviceProps.ImagePath
        }
        if ($imagePath.IndexOf($InstallDir, [StringComparison]::OrdinalIgnoreCase) -lt 0) {
            continue
        }
        $tunnel = $service.Name.Substring('WireGuardTunnel$'.Length)
        $wireguardExe = Get-WireGuardExe
        if (Test-Path $wireguardExe) {
            & $wireguardExe /uninstalltunnelservice $tunnel
        }
        else {
            & sc.exe stop $service.Name | Out-Null
            & sc.exe delete $service.Name | Out-Null
        }
        $deadline = (Get-Date).AddSeconds(20)
        while ((Get-Service -Name $service.Name -ErrorAction SilentlyContinue) -and (Get-Date) -lt $deadline) {
            Start-Sleep -Seconds 1
        }
        Write-Log ('已移除隧道服務 {0}' -f $service.Name)
    }

    # 3. 實體介面上的 /1 路由
    $trackFile = Join-Path $InstallDir 'routes-state.json'
    if (Test-Path $trackFile) {
        $parsed = Get-Content -Path $trackFile -Raw | ConvertFrom-Json
        $tracked = @(@($parsed) | Where-Object { $_ })
        foreach ($item in $tracked) {
            Remove-NetRoute -InterfaceIndex $item.IfIndex -DestinationPrefix $item.Prefix -NextHop $item.NextHop -PolicyStore ActiveStore -Confirm:$false -ErrorAction SilentlyContinue
            Write-Log ('已移除路由 {0} if={1} via {2}' -f $item.Prefix, $item.IfIndex, $item.NextHop)
        }
    }

    # 4. 安裝目錄
    Remove-Item -Path $InstallDir -Recurse -Force
    Write-Log "已刪除 $InstallDir"

    # 5. 沒有安裝紀錄就無法得知原值的項目，只提示不修改
    $regValue = Get-ItemProperty -Path 'HKLM:\SOFTWARE\WireGuard' -Name DangerousScriptExecution -ErrorAction SilentlyContinue
    if ($regValue) {
        Write-Log '登錄檔機碼 HKLM\SOFTWARE\WireGuard 的 DangerousScriptExecution 仍存在，無法得知安裝前的值，未修改' 'WARN'
    }
    if (Test-Path $QBittorrentIni) {
        $bound = Select-String -Path $QBittorrentIni -Pattern ('^Session\\InterfaceName={0}$' -f [regex]::Escape($TunnelName)) -Quiet
        if ($bound) {
            Write-Log "qBittorrent 仍綁定網路介面 $TunnelName，請在 qBittorrent 的「進階」設定改回「任何介面」" 'WARN'
        }
    }
    Write-Log '殘留清除完成'
}

#endregion

#region 動作：Status / Test

function Invoke-Status {
    $state = Read-State
    if (-not $state) {
        Write-Log '狀態：未安裝'
        return
    }
    Write-Log ('中轉機：{0}@{1}:{2}，IPv4 {3}，IPv6 {4}（{5}）' -f $state.RelayUser, $state.RelayHost, $state.RelaySshPort, $state.RelayV4, $state.RelayV6, $state.V6Mode)
    $service = Get-Service -Name ('WireGuardTunnel$' + $state.TunnelName) -ErrorAction SilentlyContinue
    $serviceText = '不存在'
    if ($service) {
        $serviceText = "$($service.Status)"
    }
    Write-Log ('隧道服務：{0}' -f $serviceText)
    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($task) {
        $info = $task | Get-ScheduledTaskInfo
        Write-Log ('排程工作：{0}，上次執行 {1}，結果 {2}' -f $task.State, $info.LastRunTime, $info.LastTaskResult)
    }
    Get-NetRoute -PolicyStore ActiveStore -ErrorAction SilentlyContinue |
        Where-Object { $_.DestinationPrefix -in @('0.0.0.0/1', '128.0.0.0/1', '::/0') -and ($_.InterfaceAlias -eq $state.TunnelName -or $_.DestinationPrefix -ne '::/0') } |
        ForEach-Object { Write-Log ('路由：{0,-14} {1} via {2} metric {3}' -f $_.DestinationPrefix, $_.InterfaceAlias, $_.NextHop, $_.RouteMetric) }
    $wgExe = Join-Path $env:ProgramFiles 'WireGuard\wg.exe'
    if (Test-Path $wgExe) {
        & $wgExe show $state.TunnelName 2>$null | Where-Object { $_ -match 'handshake|transfer|endpoint' } | ForEach-Object { Write-Log ('WireGuard：{0}' -f $_.Trim()) }
    }
}

function Get-PublicIp {
    param(
        [int]$Family,
        [string]$Bind = ''
    )

    $ErrorActionPreference = 'Continue'
    $url = 'https://api.ipify.org'
    if ($Family -eq 6) {
        $url = 'https://api64.ipify.org'
    }
    $curlArgs = @("-$Family", '-s', '-m', '10')
    if ($Bind) {
        $curlArgs += @('--interface', $Bind)
    }
    $curlArgs += $url
    $result = & curl.exe @curlArgs 2>$null
    if ($LASTEXITCODE -ne 0) {
        return ''
    }
    return "$result".Trim()
}

function Invoke-Test {
    $state = Read-State
    if (-not $state) {
        throw '未安裝'
    }
    $failures = 0

    $unbound4 = Get-PublicIp -Family 4
    $bound4 = Get-PublicIp -Family 4 -Bind $state.TunnelLocalV4
    if ($bound4 -and $bound4 -ne $unbound4) {
        Write-Log ('PASS IPv4 分流：一般流量 {0}，綁定隧道 {1}' -f $unbound4, $bound4)
    }
    else {
        Write-Log ('FAIL IPv4 分流：一般流量 {0}，綁定隧道 [{1}]' -f $unbound4, $bound4) 'ERROR'
        $failures++
    }

    if ($state.V6Enabled) {
        $unbound6 = Get-PublicIp -Family 6
        if (-not $unbound6) {
            Write-Log 'SKIP IPv6：實體網路沒有 IPv6'
        }
        else {
            $bound6 = Get-PublicIp -Family 6 -Bind $state.TunnelLocalV6
            if ($bound6 -and $bound6 -ne $unbound6) {
                Write-Log ('PASS IPv6 分流：一般流量 {0}，綁定隧道 {1}' -f $unbound6, $bound6)
            }
            else {
                Write-Log ('FAIL IPv6 分流：一般流量 {0}，綁定隧道 [{1}]' -f $unbound6, $bound6) 'ERROR'
                $failures++
            }
        }
    }

    $qb = Get-Process -Name qbittorrent -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $qb) {
        Write-Log 'SKIP 傳入連線與洩漏檢查：qBittorrent 未執行'
    }
    else {
        $tunnelAddresses = @($state.TunnelLocalV4, $state.TunnelLocalV6)
        $listening = @(Get-NetTCPConnection -OwningProcess $qb.Id -State Listen -ErrorAction SilentlyContinue)
        $nonTunnelListen = @($listening | Where-Object { $tunnelAddresses -notcontains $_.LocalAddress -and $_.LocalAddress -notin @('127.0.0.1', '::1') })
        if ($nonTunnelListen.Count -gt 0) {
            Write-Log ('FAIL qBittorrent 在非隧道位址監聽：{0}' -f (($nonTunnelListen | ForEach-Object { "$($_.LocalAddress):$($_.LocalPort)" }) -join ', ')) 'ERROR'
            $failures++
        }

        $qbPortListening = $listening | Where-Object { $_.LocalAddress -eq $state.TunnelLocalV4 -and $_.LocalPort -eq $state.QbPort }
        if ($qbPortListening -and $state.RelayV4) {
            $probe = Test-NetConnection -ComputerName $state.RelayV4 -Port $state.QbPort -WarningAction SilentlyContinue
            if ($probe.TcpTestSucceeded) {
                Write-Log ('PASS 傳入連線：{0}:{1} 經中轉機 DNAT 可連到 qBittorrent' -f $state.RelayV4, $state.QbPort)
            }
            else {
                Write-Log ('FAIL 傳入連線：{0}:{1} 連不到 qBittorrent（檢查防火牆是否允許 qbittorrent.exe 的傳入連線）' -f $state.RelayV4, $state.QbPort) 'ERROR'
                $failures++
            }
        }
        else {
            Write-Log ('SKIP 傳入連線：qBittorrent 未在 {0}:{1} 監聽' -f $state.TunnelLocalV4, $state.QbPort)
        }

        # BT 連線（443/80 以外）必須全部使用隧道位址；6771 為區網 LSD 多播
        $leakTcp = @(Get-NetTCPConnection -OwningProcess $qb.Id -ErrorAction SilentlyContinue | Where-Object {
            $_.State -notin @('Listen', 'Bound') -and
            $tunnelAddresses -notcontains $_.LocalAddress -and
            $_.LocalAddress -notin @('127.0.0.1', '::1') -and
            $_.RemotePort -notin @(80, 443)
        })
        $leakUdp = @(Get-NetUDPEndpoint -OwningProcess $qb.Id -ErrorAction SilentlyContinue | Where-Object {
            $_.LocalPort -ne 6771 -and $tunnelAddresses -notcontains $_.LocalAddress
        })
        if ($leakTcp.Count -eq 0 -and $leakUdp.Count -eq 0) {
            Write-Log 'PASS 洩漏檢查：qBittorrent 的 BT 連線全部使用隧道位址'
        }
        else {
            foreach ($item in $leakTcp) {
                Write-Log ('FAIL 洩漏 TCP {0}:{1} -> {2}:{3}' -f $item.LocalAddress, $item.LocalPort, $item.RemoteAddress, $item.RemotePort) 'ERROR'
            }
            foreach ($item in $leakUdp) {
                Write-Log ('FAIL 洩漏 UDP {0}:{1}' -f $item.LocalAddress, $item.LocalPort) 'ERROR'
            }
            $failures++
        }
    }

    if ($failures -gt 0) {
        throw "測試失敗 $failures 項"
    }
    Write-Log '測試全部通過'
}

#endregion

#region 主程式

# 取得中轉機密碼（Install / Uninstall 需要 SSH）
$script:Password = $RelayPassword
if ($RelayPasswordFile -and (Test-Path $RelayPasswordFile)) {
    $script:Password = [IO.File]::ReadAllText($RelayPasswordFile, $Utf8NoBom)
    Remove-Item -Path (Split-Path -Parent $RelayPasswordFile) -Recurse -Force -ErrorAction SilentlyContinue
}
$needsSsh = ($Action -eq 'Install') -or ($Action -eq 'Uninstall' -and -not $SkipRelay)
if ($needsSsh -and -not $script:Password -and -not $UseSshKey -and -not $RelayPasswordFile) {
    try {
        $secure = Read-Host -Prompt '中轉機 SSH 密碼（使用 SSH 金鑰請直接按 Enter）' -AsSecureString
        $plain = [Runtime.InteropServices.Marshal]::PtrToStringAuto([Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure))
        if ($plain) {
            $script:Password = $plain
        }
    }
    catch {
        $script:Password = ''
    }
}

# 自動提升權限：以系統管理員身分重新執行，並即時顯示輸出
if (-not (Test-IsAdmin)) {
    $log = Join-Path $env:TEMP ('BtRelay-{0}.log' -f [guid]::NewGuid().ToString('N'))
    $argList = New-Object System.Collections.Generic.List[string]
    foreach ($item in @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"{0}"' -f $PSCommandPath))) {
        $argList.Add($item)
    }
    foreach ($entry in $PSBoundParameters.GetEnumerator()) {
        if ($entry.Key -in @('RelayPassword', 'RelayPasswordFile', 'LogPath')) {
            continue
        }
        if ($entry.Value -is [System.Management.Automation.SwitchParameter]) {
            if ($entry.Value.IsPresent) {
                $argList.Add("-$($entry.Key)")
            }
            continue
        }
        $argList.Add("-$($entry.Key)")
        $argList.Add(('"{0}"' -f $entry.Value))
    }

    $secretDir = $null
    if ($script:Password) {
        $secretDir = Join-Path $env:TEMP ('BtRelay-{0}' -f [guid]::NewGuid().ToString('N'))
        New-PrivateDirectory -Path $secretDir -IncludeCurrentUser
        $passwordFile = Join-Path $secretDir 'relay.pw'
        [IO.File]::WriteAllText($passwordFile, $script:Password, $Utf8NoBom)
        $argList.Add('-RelayPasswordFile')
        $argList.Add(('"{0}"' -f $passwordFile))
    }
    elseif ($needsSsh) {
        $argList.Add('-UseSshKey')
    }
    $argList.Add('-LogPath')
    $argList.Add(('"{0}"' -f $log))

    $exitCode = 1
    try {
        $process = Start-Process -FilePath powershell.exe -Verb RunAs -WindowStyle Hidden -ArgumentList ($argList -join ' ') -PassThru
        $offset = 0
        $buffer = ''
        $finished = $false
        while (-not $finished) {
            Start-Sleep -Milliseconds 400
            if (Test-Path $log) {
                $stream = [IO.File]::Open($log, 'Open', 'Read', 'ReadWrite')
                try {
                    [void]$stream.Seek($offset, 'Begin')
                    $reader = New-Object IO.StreamReader($stream, $Utf8NoBom)
                    $buffer += $reader.ReadToEnd()
                    $offset = $stream.Length
                }
                finally {
                    $stream.Dispose()
                }
                while ($buffer.Contains("`n")) {
                    $index = $buffer.IndexOf("`n")
                    $line = $buffer.Substring(0, $index).TrimEnd("`r")
                    $buffer = $buffer.Substring($index + 1)
                    if ($line -match '^\[EXIT\] (\d+)$') {
                        $exitCode = [int]$Matches[1]
                        $finished = $true
                    }
                    else {
                        Write-Host $line
                    }
                }
            }
            if (-not $finished -and $process.HasExited) {
                Start-Sleep -Milliseconds 500
                if (-not (Test-Path $log) -or ((Get-Item $log).Length -le $offset)) {
                    $finished = $true
                }
            }
        }
    }
    catch {
        Write-Host ('[ERROR] 無法以系統管理員身分執行：{0}' -f $_.Exception.Message)
    }
    finally {
        Remove-Item -Path $log -Force -ErrorAction SilentlyContinue
        if ($secretDir) {
            Remove-Item -Path $secretDir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    exit $exitCode
}

$script:LogPath = $LogPath
$exitCode = 0
try {
    switch ($Action) {
        'Install' {
            Invoke-Install
        }
        'Uninstall' {
            Invoke-Uninstall
        }
        'Status' {
            Invoke-Status
        }
        'Test' {
            Invoke-Test
        }
        'Cleanup' {
            Invoke-Cleanup
        }
    }
}
catch {
    Write-Log ('Status: 失敗') 'ERROR'
    Write-Log ('Root Cause: {0}' -f $_.Exception.Message) 'ERROR'
    Write-Log ('位置：{0}' -f ($_.InvocationInfo.PositionMessage -replace "`r?`n", ' ')) 'ERROR'
    if ($Action -eq 'Install') {
        Write-Log 'Suggested Fix: 排除原因後執行 -Action Uninstall 清除已完成的步驟，再重新 Install' 'ERROR'
    }
    $exitCode = 1
}
finally {
    Clear-Ssh
    if ($script:LogPath) {
        [IO.File]::AppendAllText($script:LogPath, "[EXIT] $exitCode`r`n", $Utf8NoBom)
    }
}
exit $exitCode

#endregion
