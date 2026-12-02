# BtRelay

BtRelay 讓 Windows 上的 qBittorrent 經由 Linux 中轉機收發 BT 流量。電腦與中轉機之間以 WireGuard 隧道連線，中轉機再以 DNAT / SNAT 轉送封包。電腦上的其他程式維持使用原本的網路。

電腦端與中轉機端的每一項修改都會寫入安裝紀錄，移除時依紀錄逐項還原。

## 功能

1. 一個指令即可完成兩端的部署：
    * 電腦端會安裝 WireGuard for Windows、建立隧道服務與路由維護排程，並修改 qBittorrent 設定。
    * 中轉機端會透過 SSH 安裝 wireguard-tools，並建立 WireGuard 介面與 iptables 規則。
2. 只有綁定隧道介面的程式（qBittorrent）會經由中轉機連線，瀏覽器、遊戲等其他程式的流量不受影響。
3. 中轉機會把轉送範圍（預設為 TCP 與 UDP 42000-43000）以 DNAT 轉送到電腦，因此其他 BT 用戶端可以主動連線到 qBittorrent。
4. 腳本會把 qBittorrent 的網路介面綁定到隧道、設定監聽埠，並關閉 UPnP / NAT-PMP。原本的設定值會保存在安裝紀錄中，移除時還原。
5. 中轉機與電腦都有 IPv6 時，腳本會自動建立 IPv6 隧道。若中轉機另有專用的 IPv6 位址，可以指定該位址，讓它的所有連接埠都轉送到電腦。
6. 路由維護排程會在開機時、每分鐘，以及網路連線變更時修正路由，因此 PPPoE 重新撥號或切換網路後會自動恢復。
7. 內建的測試會驗證分流是否正確、外部能否連線到 qBittorrent 的監聽埠，以及 qBittorrent 是否有未經隧道的流量。
8. `BtRelay-Menu.cmd` 提供互動式選單，可以執行安裝、重新部署、移除、測試、查看狀態與清除殘留檔案。

## 運作原理

```mermaid
flowchart LR
    subgraph PC[Windows 電腦]
        QB[qBittorrent<br/>綁定 wg-bt 10.77.0.2]
        APP[其他程式]
    end
    subgraph VPS[Linux 中轉機]
        WG[wgbt0 10.77.0.1]
    end
    QB <-->|WireGuard UDP 41820| WG
    WG <-->|SNAT 對外連線 / DNAT 42000-43000 傳入連線| NET((網際網路))
    APP <-->|實體網路| NET
```

1. 隧道設定使用 `Table = off`，因此 WireGuard 不會自動加入路由。
2. 路由維護腳本會在實體上行介面加入 `0.0.0.0/1` 與 `128.0.0.0/1` 兩條路由，metric 與原本的預設路由相同，所以一般流量的路徑不會改變。
3. 隧道介面也會加入相同的兩條 `/1` 路由，但 metric 設為 9999。只有來源位址綁定在隧道上的連線會使用這兩條路由。
4. 使用 `/1` 而不使用 `/0` 的原因有兩個：
    * Windows 在 PPPoE（RAS）連線時，處理綁定來源位址的 IPv4 路由查詢，不會採用其他介面的 `0.0.0.0/0`。
    * `AllowedIPs` 同樣拆成兩個 `/1`，避免 WireGuard for Windows 在遇到單一 `/0` 時啟用 kill switch。
5. 路由維護腳本遵循以下安全原則：
    * 實體介面的 `/1` 路由不齊全時，腳本會移除隧道上的 `/1` 路由，避免全機流量被導入隧道。
    * 偵測到其他程式（例如全域 VPN）建立的 `/1` 路由時，腳本會暫停 IPv4 隧道路由，不介入對方的設定。
    * 實體網路沒有 IPv6 時，腳本不會加入隧道的 IPv6 預設路由。

## 系統需求

### 電腦端

1. 作業系統須為 Windows 10 或 Windows 11，並使用 Windows PowerShell 5.1。
2. 須安裝選用功能「OpenSSH 用戶端」（`ssh.exe`）。
3. qBittorrent 須至少啟動並關閉過一次，讓設定檔 `%APPDATA%\qBittorrent\qBittorrent.ini` 存在。
4. 須具備系統管理員權限。腳本會自動要求提升權限。
5. 未安裝 WireGuard for Windows 時，腳本會以 winget 安裝；winget 安裝失敗時，改從官方網站下載安裝程式。

### 中轉機端

1. 須為具有公開 IPv4 位址的 Linux 主機。
2. 發行版須為 Debian、Ubuntu（使用 apt）或 RHEL 系列（使用 dnf）。
3. SSH 須以 root 登入，或使用可免密碼執行 sudo 的帳號。
4. 須已安裝 `ip`、`iptables`、`ip6tables`、`sysctl`、`systemctl`、`ss`。腳本只會自動安裝 wireguard-tools，缺少其他指令時會直接中止。
5. 不支援執行中的 firewalld，腳本偵測到 firewalld 正在執行時會中止。
6. 中轉機本身的防火牆（例如 ufw）與服務商的安全群組，必須放行 UDP 41820 與轉送範圍。腳本只會處理 FORWARD 與 NAT 規則，不會修改 INPUT 規則。

### 已測試的環境

| 項目 | 已測試 | 未測試 |
|---|---|---|
| 電腦端 | Windows 11，以 PPPoE 撥號上網 | Windows 10，以及經由路由器 DHCP 上網的環境 |
| 中轉機端 | Debian 12 | Ubuntu、RHEL 系列 |

## 安裝

### 使用選單

1. 下載本專案（使用 `git clone` 或 Download ZIP）。
2. 完全結束 qBittorrent。qBittorrent 預設在關閉視窗時會縮到系統匣，必須從系統匣圖示選擇結束；腳本最多等待 300 秒。
3. 按兩下 `BtRelay-Menu.cmd`，選擇「安裝」。
4. 依序輸入中轉機位址、帳號、SSH 連接埠與密碼。密碼欄位直接按 Enter 表示使用 SSH 金鑰登入。
5. 安裝完成後啟動 qBittorrent，再從選單選擇「測試」。

選單會把中轉機位址、帳號與 SSH 連接埠記錄在 `BtRelay-Menu.json`，不會儲存密碼。

### 使用指令

```powershell
# 安裝（以密碼登入）
powershell -ExecutionPolicy Bypass -File .\BtRelay.ps1 -Action Install -RelayHost 203.0.113.10 -RelayPassword 'secret'

# 安裝（以 SSH 金鑰登入，並指定中轉機的專用 IPv6 位址）
powershell -ExecutionPolicy Bypass -File .\BtRelay.ps1 -Action Install -RelayHost 203.0.113.10 -RelayIPv6 2001:db8::10 -UseSshKey

# 測試
powershell -ExecutionPolicy Bypass -File .\BtRelay.ps1 -Action Test

# 完整移除
powershell -ExecutionPolicy Bypass -File .\BtRelay.ps1 -Action Uninstall -RelayPassword 'secret'
```

### 測試項目

| 項目 | 通過條件 |
|---|---|
| IPv4 分流 | 未綁定來源位址時，對外 IP 是實體網路的位址；綁定隧道位址時，對外 IP 是中轉機的位址。 |
| IPv6 分流 | 判斷方式與 IPv4 相同。實體網路沒有 IPv6 時略過此項。 |
| 傳入連線 | 連線到中轉機 IP 上的 qBittorrent 監聽埠時，可以經由 DNAT 連到 qBittorrent。 |
| 洩漏檢查 | qBittorrent 的 BT 連線全部使用隧道位址。檢查時排除 80 / 443 連接埠與區域網路的 LSD（6771）。 |

1. 傳入連線與洩漏檢查需要 qBittorrent 正在執行。
2. 傳入連線測試失敗時，請確認 Windows 防火牆允許 `qbittorrent.exe` 的傳入連線。
3. 對外 IP 是以 Windows 內建的 `curl.exe` 查詢 `api.ipify.org` 取得。

## 選單項目

| 按鍵 | 項目 | 說明 |
|---|---|---|
| 1 | 安裝 | 執行全新安裝。已安裝時會拒絕執行，請改用「重新部署」。 |
| 2 | 重新部署 | 先完整移除，確認安裝目錄已刪除後再重新安裝。 |
| 3 | 移除 | 可選擇完整移除，或只移除電腦端。中轉機已不存在或無法連線時，請選擇只移除電腦端。 |
| 4 | 測試 | 執行 `-Action Test`。 |
| 5 | 詳細狀態 | 執行 `-Action Status`，顯示安裝紀錄、路由、排程與 WireGuard 交握狀態。 |
| 6 | 清除殘留檔案 | 執行 `-Action Cleanup`。 |

操作方式：使用方向鍵或數字鍵選擇項目，按 Enter 確認，按 R 重新整理，按 0 離開。

## 參數

| 參數 | 預設值 | 說明 |
|---|---|---|
| `-Action` | `Status` | 要執行的動作，可用的值為 `Install`、`Uninstall`、`Status`、`Test`、`Cleanup`。 |
| `-RelayHost` | 無 | 中轉機位址，執行 `Install` 時必須指定。 |
| `-RelayUser` | `root` | SSH 登入帳號。 |
| `-RelaySshPort` | `22` | SSH 連接埠。 |
| `-RelayPassword` | 無 | SSH 登入密碼。 |
| `-UseSshKey` | 關閉 | 改用 SSH 金鑰登入。 |
| `-RelayIPv6` | 無 | 中轉機上已指派的專用 IPv6 位址。指定後，該位址的所有連接埠都會轉送到電腦。 |
| `-WgPort` | `41820` | WireGuard 使用的 UDP 連接埠，不可落在轉送範圍內。 |
| `-PortRangeStart` | `42000` | 轉送範圍的起始連接埠。 |
| `-PortRangeEnd` | `43000` | 轉送範圍的結束連接埠。 |
| `-QbPort` | `42001` | qBittorrent 監聽埠。此值加 1 作為 SSL 連接埠，兩者都必須落在轉送範圍內。 |
| `-TunnelName` | `wg-bt` | 電腦端的隧道名稱。 |
| `-TunnelV4Prefix` | `10.77.0` | 隧道使用的 IPv4 網段（`/30`）。與現有網段衝突時請修改。 |
| `-TunnelV6Prefix` | `fd77::` | 隧道使用的 IPv6 網段（`/64`）。 |
| `-SkipQBittorrent` | 關閉 | 不修改 qBittorrent 設定。 |
| `-QBittorrentIni` | `%APPDATA%\qBittorrent\qBittorrent.ini` | qBittorrent 設定檔路徑。使用可攜版時必須指定。 |
| `-QBittorrentWaitSeconds` | `300` | 等待 qBittorrent 結束的秒數。 |
| `-KeepWireGuard` | 關閉 | 移除時保留 WireGuard for Windows。 |
| `-SkipRelay` | 關閉 | 移除時略過中轉機，適用於中轉機已不存在的情況。 |

## 移除

`-Action Uninstall` 會依安裝紀錄還原以下項目：

1. 把 qBittorrent 設定還原為安裝前的值。
2. 刪除排程 `BtRelay-Routes`、隧道服務 `WireGuardTunnel$wg-bt`，以及實體介面上的 `/1` 路由。
3. 在中轉機上停用 `wg-quick@wgbt0`，刪除 iptables 規則與設定檔，並把 sysctl 還原為安裝前的值。wireguard-tools 與 `/etc/wireguard` 若是由本腳本安裝或建立，也會一併移除。
4. 把登錄檔機碼 `HKLM\SOFTWARE\WireGuard` 中的 `DangerousScriptExecution` 值還原為安裝前的狀態。
5. WireGuard for Windows 若是由本腳本安裝，會一併解除安裝；加上 `-KeepWireGuard` 則會保留。
6. 刪除 `C:\ProgramData\BtRelay` 與暫存檔。

任何一項失敗時，腳本會保留安裝目錄並列出未完成的項目。排除問題後，再執行一次 `Uninstall` 即可。

### 清除殘留

執行過程被中斷（例如直接關閉視窗）時，可能會留下暫存檔。`-Action Cleanup` 的處理範圍如下：

1. 一律清除 `%TEMP%\BtRelay-<guid>.log`、`%TEMP%\BtRelay-<guid>\` 與 `C:\ProgramData\BtRelay\tmp-<guid>\`。
2. 沒有安裝紀錄（`state.json`）但安裝目錄仍然存在時，另外清除排程、設定檔指向安裝目錄的隧道服務、`/1` 路由與安裝目錄。
3. 已安裝時只清除暫存檔。若要完整移除，請使用 `Uninstall`。
4. 偵測到另一個 BtRelay 正在執行時，會拒絕清除。

## 檔案位置

| 位置 | 內容 |
|---|---|
| `C:\ProgramData\BtRelay\` | 隧道設定（含私鑰）、路由維護腳本、安裝紀錄、專用的 `known_hosts` 與路由紀錄 `routes.log`。 |
| `/etc/wireguard/wgbt0.conf` | 中轉機的 WireGuard 介面設定。 |
| `/etc/wireguard/bt-relay/` | 中轉機的安裝紀錄與 iptables 規則腳本。 |
| `/etc/sysctl.d/99-bt-relay.conf` | 中轉機的 IP 轉送設定。 |

`C:\ProgramData\BtRelay\` 只有系統管理員與 SYSTEM 可以讀取。

## 安全性說明

1. **`DangerousScriptExecution`：** WireGuard for Windows 預設禁止執行設定檔中的 `PostUp` 等腳本。本工具需要透過 `PostUp` 維護路由，因此安裝時會把登錄檔中的這個值設為 1。此設定對本機所有 WireGuard 隧道生效，移除時會還原。
2. **中轉機主機金鑰：** 第一次連線時會自動接受主機金鑰（`StrictHostKeyChecking=accept-new`），並記錄在專用的 `known_hosts`，不會修改使用者的 `~/.ssh/known_hosts`。之後若主機金鑰改變，連線會失敗。
3. **密碼處理：**
    * 密碼不會寫入安裝紀錄。
    * 執行期間，密碼暫存在只有系統管理員可以讀取的目錄，執行結束後刪除。
    * 選單傳遞密碼時，暫存目錄的權限只開放給目前使用者，主腳本讀取後立即刪除。
    * 建議改用 SSH 金鑰登入（`-UseSshKey`）。
4. **中轉機權限：** 腳本以 root 權限修改 iptables 與 sysctl（啟用 IP 轉送）。

## 疑難排解

1. **qBittorrent 沒有監聽連接埠：**
    * Windows 動態連接埠範圍（49152-65535）內的連接埠，可能在開機時被 Hyper-V 或 WinNAT 保留，導致 qBittorrent 綁定失敗。
    * 預設的轉送範圍 42000-43000 已避開動態連接埠範圍。自訂範圍時，請以 `netsh int ipv4 show excludedportrange protocol=tcp` 確認範圍內的連接埠沒有被保留。
2. **隧道服務無法啟動：** 請執行 `"C:\Program Files\WireGuard\wireguard.exe" /dumplog` 查看失敗原因。
3. **路由異常：** 請查看 `C:\ProgramData\BtRelay\routes.log`。
4. **無法完成交握：** 請確認中轉機的防火牆與服務商的安全群組已放行 UDP 41820。
5. **修改腳本後出現亂碼或語法錯誤：** `.ps1` 必須以 UTF-8 BOM 儲存。Windows PowerShell 5.1 讀取無 BOM 的 UTF-8 檔案時，會以系統字碼頁（例如 Big5）解讀內容，導致中文註解破壞下一行程式碼。

## 授權

本專案採用 [MIT License](LICENSE) 授權。
