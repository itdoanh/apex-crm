<#
.SYNOPSIS
    WATCHDOG DICH VU APEX — Tự động phát hiện và khởi động lại dịch vụ chết.
.DESCRIPTION
    Script này được Task Scheduler gọi mỗi 1 phút (task `Apex_Service_Watchdog`).

    BỐI CẢNH (sự cố 2026-12-02):
      - Caddy (web server) chết lúc 05:01 ngày 02/12/2026 ⇒ toàn bộ website
        (crm.hanghoaphaisinh.net, landing pages, test env) trả ERR_CONNECTION_TIMED_OUT.
      - Task `Apex_Caddy_Server` CÓ `RestartCount=5` / `RestartInterval=PT1M`, nên Task
        Scheduler chỉ thử khởi động lại 5 lần trong 5 phút. Nếu Caddy tiếp tục lỗi
        (ví dụ port 80/443 chưa được giải phóng → "address already in use") thì
        Task Scheduler BỎ CUỘC vĩnh viễn ⇒ task chuyển sang `Ready` và không ai
        khởi động lại ⇒ web sập cho tới khi có người restart thủ công.
      - `ExecutionTimeLimit = P365D` ⇒ sau 1 năm Task Scheduler tự dừng task, cũng
        không tự phục hồi.
      - Ngoài ra Task Scheduler KHÔNG quay lại log stdout/stderr ⇒ mất toàn bộ
        dấu vết lỗi lúc khởi động.

    GIẢI PHÁP:
      Watchdog chạy định kỳ, kiểm tra từng dịch vụ theo 2 tầng:
        Tầng 1 — tiến trình: có process đang chạy không?
        Tầng 2 — cổng lắng nghe: port có đang LISTEN không?
        Tầng 3 — HTTP: endpoint có trả 200 không?

      Nếu bất kỳ tầng nào fail ⇒ khởi động lại qua Task Scheduler
      (`schtasks /End` + `schtasks /Run`), với cơ chế giải phóng port và
        backoff thủ công để tránh vòng lặp restart liên tục.

    LƯU Ý AN TOÀN:
      - Script KHÔNG đụng vào dữ liệu nghiệp vụ (không tạo/xoá lead).
      - Script chỉ restart dịch vụ web/backend.
      - Có "circuit breaker": sau N lần restart liên tiếp thất bại trong M phút thì
        dừng thử lại để tránh spam log, và ghi cảnh báo vào file log.
.NOTES
    Yêu cầu quyền Administrator (chạy dưới SYSTEM qua Task Scheduler).
    Định kỳ: 1 phút/lần.
#>
[CmdletBinding()]
param(
    # Task Scheduler của từng dịch vụ
    [string]$CaddyTask     = "Apex_Caddy_Server",
    [string]$BackendTask   = "Apex_Backend_Server",
    [string]$BackendTestTask = "Apex_Backend_Server_Test",

    # Ngưỡng coi là "chết"
    [int]$CaddyPort          = 443,
    [int]$BackendPort        = 8080,
    [int]$BackendTestPort    = 8081,

    # Circuit breaker: sau $MaxRestarts lần restart trong $WindowMinutes phút mà
    # dịch vụ vẫn chết ⇒ tạm dừng, không spam restart
    [int]$MaxRestarts = 5,
    [int]$WindowMinutes = 15,

    # File log riêng của watchdog
    [string]$WatchdogLog = "C:\apex\backend\logs\watchdog.log",

    # Số giây chờ giữa End và Run để port 80/443 được giải phóng
    [int]$RestartDelaySeconds = 5
)

$ErrorActionPreference = 'Continue'

# ---------------------------------------------------------------------------
# HÀM TIỆN ÍCH
# ---------------------------------------------------------------------------

function Write-WatchdogLog {
    param([string]$Level, [string]$Message)
    $ts = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
    $line = "[$ts] [$Level] $Message"
    try {
        $dir = Split-Path -Parent $WatchdogLog
        if ($dir -and -not (Test-Path $dir)) {
            New-Item -ItemType Directory -Force -Path $dir | Out-Null
        }
        Add-Content -Path $WatchdogLog -Value $line -Encoding UTF8
    } catch {
        # Không được phép để lỗi log làm hỏng watchdog
    }
    # Console (Task Scheduler nuốt output, nhưng hữu ích khi chạy tay)
    switch ($Level) {
        "ERROR" { Write-Host $line -ForegroundColor Red }
        "WARN"  { Write-Host $line -ForegroundColor Yellow }
        "INFO"  { Write-Host $line -ForegroundColor Gray }
        default { Write-Host $line }
    }
}

function Test-PortListening {
    param([int]$Port)
    try {
        $conn = Get-NetTCPConnection -State Listen -LocalPort $Port -ErrorAction SilentlyContinue
        return ($null -ne $conn -and @($conn).Count -gt 0)
    } catch {
        return $false
    }
}

function Test-HttpEndpoint {
    param(
        [string]$Url,
        [int]$TimeoutSec = 10,
        [string]$HostHeader = ""
    )
    try {
        $headers = @{}
        if ($HostHeader) { $headers['Host'] = $HostHeader }
        $r = Invoke-WebRequest -Uri $Url -Headers $headers -UseBasicParsing -TimeoutSec $TimeoutSec -MaximumRedirection 0 -ErrorAction Stop
        return ($r.StatusCode -eq 200)
    } catch {
        # 308/301 là hợp lệ (HTTP -> HTTPS redirect) ⇒ coi như còn sống
        if ($_.Exception.Response -and $_.Exception.Response.StatusCode.value__ -in 301, 302, 307, 308) {
            return $true
        }
        # PowerShell 5.1: Content la Byte[] nen khong goi .Substring duoc
        return $false
    }
}

function Test-HttpsEndToEnd {
    # Kiem tra HTTPS that voi SNI dung (curl --resolve) - xac nhan Caddy + TLS +
    # certificate + upstream backend deu song. Khong dung cho may khong co curl.
    param(
        [string]$Hostname,
        [string]$Path = "/health",
        [int]$TimeoutSec = 15
    )
    $curl = Get-Command curl.exe -ErrorAction SilentlyContinue
    if (-not $curl) { return $null }
    try {
        $out = & $curl.Source -s -o NUL -w "%{http_code}" --max-time $TimeoutSec `
            --resolve "$Hostname`:443`:127.0.0.1" "https://$Hostname$Path" 2>$null
        $code = ($out | Select-Object -Last 1).ToString().Trim()
        if ($code -eq '200') { return $true }
        # 301/302/308 = redirect hop le (van chung minh Caddy + TLS + upstream song)
        if ($code -in '301','302','307','308') { return $true }
        return $false
    } catch {
        return $false
    }
}

function Get-ScheduledTaskState {
    param([string]$TaskName)
    try {
        $t = Get-ScheduledTask -TaskName $TaskName -ErrorAction Stop
        return $t.State.ToString()
    } catch {
        return "MISSING"
    }
}

function Get-RestartHistory {
    param([string]$ServiceKey)
    $markerFile = Join-Path $env:TEMP "apex_watchdog_restart_$ServiceKey.txt"
    $now = Get-Date
    $recent = @()
    if (Test-Path $markerFile) {
        try {
            $recent = @(Get-Content $markerFile | ForEach-Object {
                if ($_ -and [datetime]::TryParse($_, [ref]([datetime]$null))) {
                    [datetime]::Parse($_)
                }
            } | Where-Object { $_ -and ($now - $_).TotalMinutes -le $WindowMinutes })
        } catch {
            $recent = @()
        }
    }
    return @{ File = $markerFile; Recent = $recent }
}

function Add-RestartHistory {
    param([string]$ServiceKey, [string]$MarkerFile)
    try {
        Add-Content -Path $MarkerFile -Value ((Get-Date).ToString("yyyy-MM-dd HH:mm:ss")) -Encoding UTF8
    } catch { }
}

# ---------------------------------------------------------------------------
# KIỂM TRA + KHỞI ĐỘNG LẠI 1 DỊCH VỤ
# ---------------------------------------------------------------------------

function Invoke-ServiceGuard {
    param(
        [string]$ServiceKey,
        [string]$TaskName,
        [int]$Port,
        [string]$HealthUrl = "",
        [string]$HealthHost = "",
        [string]$E2eHostname = "",
        [string[]]$ExpectedProcess = @(),
        # $true  = chỉ restart khi PORT chết (dùng cho reverse proxy: nếu port còn
        #          lên mà HTTP fail thì nguyên nhân là upstream backend, không phải
        #          proxy - kill proxy là vô ích và gây giật web)
        # $false = restart khi port chết HOẶC HTTP health fail (dùng cho backend)
        [bool]$RestartOnPortDownOnly = $false
    )

    # Task không tồn tại ⇒ không can thiệp (có thể môi trường test không cài)
    $state = Get-ScheduledTaskState -TaskName $TaskName
    if ($state -eq "MISSING") {
        Write-WatchdogLog -Level "INFO" -Message "$ServiceKey : task '$TaskName' khong ton tai - bo qua"
        return
    }

    $portUp = Test-PortListening -Port $Port
    $httpUp = $true
    if ($HealthUrl) {
        $httpUp = Test-HttpEndpoint -Url $HealthUrl -HostHeader $HealthHost
    }
    # Kiem tra HTTPS end-to-end (SNI dung) - xac nhan Caddy + TLS + upstream
    $e2e = $null
    if ($E2eHostname) {
        $e2e = Test-HttpsEndToEnd -Hostname $E2eHostname
        if ($null -ne $e2e -and $e2e) {
            $httpUp = $true
        }
    }

    if ($portUp -and $httpUp) {
        $e2eMsg = ""
        if ($null -ne $e2e) { $e2eMsg = ", e2e=$e2e" }
        Write-WatchdogLog -Level "INFO" -Message "$ServiceKey : OK (port $Port listening, task=$state$e2eMsg)"
        return
    }

    # Reverse proxy: port con len => khong phai loi cua proxy => KHONG restart proxy
    if ($RestartOnPortDownOnly -and $portUp) {
        Write-WatchdogLog -Level "WARN" -Message "$ServiceKey : port $Port van listening nhung HTTP health fail ($HealthUrl) - bo qua restart $ServiceKey (nghi do upstream backend chet)"
        return
    }

    # --- Dịch vụ đang chết => cần restart ---
    $reason = @()
    if (-not $portUp) { $reason += "port $Port khong listening" }
    if (-not $httpUp) { $reason += "HTTP health fail ($HealthUrl)" }
    $reasonText = $reason -join " + "

    Write-WatchdogLog -Level "ERROR" -Message "$ServiceKey : DOWN - $reasonText (task=$state) - thuc hien khoi dong lai"

    # Circuit breaker
    $hist = Get-RestartHistory -ServiceKey $ServiceKey
    if (@($hist.Recent).Count -ge $MaxRestarts) {
        Write-WatchdogLog -Level "WARN" -Message "$ServiceKey : BO QUA restart - da restart $($MaxRestarts) lan trong $WindowMinutes phút (circuit breaker). Can kiem tra thu cong: schtasks /Run /TN `"$TaskName`""
        return
    }

    # Dọn tiến trình cũ còn sót (đặc biệt Caddy giữ socket 80/443)
    foreach ($procName in $ExpectedProcess) {
        $procs = Get-Process -Name $procName -ErrorAction SilentlyContinue
        foreach ($p in $procs) {
            Write-WatchdogLog -Level "WARN" -Message "$ServiceKey : tien trinh con tre '$procName' (PID $($p.Id)) - ket thuc de giai phong port"
            try { Stop-Process -Id $p.Id -Force -ErrorAction Stop } catch { }
        }
    }
    Start-Sleep -Seconds 2

    # Giải phóng port nếu vẫn còn giữ
    if (-not (Test-PortListening -Port $Port)) {
        Write-WatchdogLog -Level "INFO" -Message "$ServiceKey : port $Port da sanh sang"
    } else {
        Write-WatchdogLog -Level "WARN" -Message "$ServiceKey : port $Port van bi giu - thu giai phong bang netstat"
        $kill = netstat -ano | Select-String (":$Port\s+.*LISTENING")
        foreach ($k in $kill) {
            $parts = ($k -split '\s+') | Where-Object { $_ }
            $pidToKill = $parts[-1]
            if ($pidToKill -match '^\d+$') {
                try {
                    Stop-Process -Id ([int]$pidToKill) -Force -ErrorAction SilentlyContinue
                    Write-WatchdogLog -Level "WARN" -Message "$ServiceKey : da kill PID $pidToKill giu port $Port"
                } catch { }
            }
        }
        Start-Sleep -Seconds 2
    }

    # Khởi động lại qua Task Scheduler
    try {
        schtasks /End /TN $TaskName 2>&1 | Out-Null
    } catch { }
    Start-Sleep -Seconds $RestartDelaySeconds
    $out = schtasks /Run /TN $TaskName 2>&1
    Add-RestartHistory -ServiceKey $ServiceKey -MarkerFile $hist.File

    Write-WatchdogLog -Level "INFO" -Message "$ServiceKey : da lenh 'schtasks /Run /TN $TaskName' - $out"

    # Xác minh sau restart
    Start-Sleep -Seconds 12
    if (Test-PortListening -Port $Port) {
        Write-WatchdogLog -Level "INFO" -Message "$ServiceKey : khoi dong lai THANH CONG (port $Port listening)"
    } else {
        Write-WatchdogLog -Level "ERROR" -Message "$ServiceKey : khoi dong lai THAT BAI (port $Port van khong listening)"
    }
}

# ---------------------------------------------------------------------------
# MAIN
# ---------------------------------------------------------------------------

Write-WatchdogLog -Level "INFO" -Message "===== Watchdog bat dau ====="

    # 1. Caddy - web server (quan trong nhat: sap Caddy = toan bo web down)
    # ⚠️ Health check dùng HTTP (không HTTPS) trên 127.0.0.1:
    #    HTTPS se that bai vi SNI cua 127.0.0.1 khong khop chung thuc
    #    On-Demand TLS => Caddy tu choi => watchdog restart lien tuc (web giat).
    #    Port 443 van duoc kiem tra rieng (Test-PortListening) nen van phat hien
    #    duoc chet that.
    Invoke-ServiceGuard `
        -ServiceKey "caddy" `
        -TaskName $CaddyTask `
        -Port $CaddyPort `
        -HealthUrl "http://127.0.0.1/health" `
        -HealthHost "crm.hanghoaphaisinh.net" `
        -E2eHostname "crm.hanghoaphaisinh.net" `
        -ExpectedProcess @("caddy") `
        -RestartOnPortDownOnly $true

# 2. Backend production
Invoke-ServiceGuard `
    -ServiceKey "backend" `
    -TaskName $BackendTask `
    -Port $BackendPort `
    -HealthUrl "http://127.0.0.1:$BackendPort/health" `
    -ExpectedProcess @("apex-server")

# 3. Backend test (thiếu cũng không sao - script bỏ qua nếu task không tồn tại)
Invoke-ServiceGuard `
    -ServiceKey "backend_test" `
    -TaskName $BackendTestTask `
    -Port $BackendTestPort `
    -HealthUrl "http://127.0.0.1:$BackendTestPort/health" `
    -ExpectedProcess @("apex-server")

Write-WatchdogLog -Level "INFO" -Message "===== Watchdog ket thuc ====="
