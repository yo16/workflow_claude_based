#requires -Version 7.0
<#
.SYNOPSIS
    data/articles.jsonl の未送信レコードを Google スプレッドシートの Web アプリ
    （appsscript/Code.gs）へ POST して追記させる出力ステージ（③）。

.DESCRIPTION
    - Web アプリ URL とシークレットは scripts/Export-ToSheet.env（KEY=VALUE 形式）で渡す。
      鍵ファイル不要・OS環境変数の設定も不要。優先順位は 引数 > .env > OS環境変数。
        SHEET_WEBAPP_URL      … デプロイした /exec の URL
        SHEET_WEBHOOK_SECRET  … Code.gs の SECRET と一致させる合言葉
      .env は配布物・GitHub に含めず、Export-ToSheet.env.sample を雛形として同梱する。
    - data/sheet-state.json に送信済み URL を記録し、未送信分のみ POST する。
      Web アプリ側も url 基準で重複排除するため、二重登録は起きない（冪等）。
    - POST 成功時のみ台帳を更新するので、失敗時は次回再送される。

.NOTES
    送信 JSON: { secret, articles: [ { url, lastmod, title, categories[], tags[],
                 contents_summary_en, contents_summary_jp, fetched_at } ] }
#>
[CmdletBinding()]
param(
    [string]$WebAppUrl,
    [string]$Secret,
    [string]$EnvFile      = (Join-Path $PSScriptRoot 'Export-ToSheet.env'),
    [string]$ArticlesFile = (Join-Path (Split-Path $PSScriptRoot -Parent) 'data/articles.jsonl'),
    [string]$StateFile    = (Join-Path (Split-Path $PSScriptRoot -Parent) 'data/sheet-state.json'),
    [string]$LogDir       = (Join-Path (Split-Path $PSScriptRoot -Parent) 'logs'),
    [int]   $MaxRetries   = 3
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

New-Item -ItemType Directory -Force -Path $LogDir | Out-Null
$LogFile = Join-Path $LogDir ((Get-Date -Format 'yyyy-MM-dd') + '-sheet.log')

function Write-Log {
    param([string]$Message)
    $line = '[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    Write-Host $line
    Add-Content -Path $LogFile -Value $line -Encoding utf8
}

# ---- 設定の解決（優先順位: 引数 > .env ファイル > OS環境変数）------------
$envVars = @{}
if (Test-Path $EnvFile) {
    foreach ($line in Get-Content $EnvFile) {
        $t = $line.Trim()
        if (-not $t -or $t.StartsWith('#')) { continue }
        $idx = $t.IndexOf('=')
        if ($idx -lt 1) { continue }
        $key = $t.Substring(0, $idx).Trim()
        $val = $t.Substring($idx + 1).Trim()
        # 値を囲むクオートがあれば除去
        if ($val.Length -ge 2 -and
            (($val.StartsWith('"') -and $val.EndsWith('"')) -or
             ($val.StartsWith("'") -and $val.EndsWith("'")))) {
            $val = $val.Substring(1, $val.Length - 2)
        }
        $envVars[$key] = $val
    }
}

function Resolve-Setting {
    param([string]$ParamValue, [string]$Key)
    if (-not [string]::IsNullOrWhiteSpace($ParamValue)) { return $ParamValue }
    if ($envVars.ContainsKey($Key) -and -not [string]::IsNullOrWhiteSpace($envVars[$Key])) { return $envVars[$Key] }
    $osVal = [System.Environment]::GetEnvironmentVariable($Key)
    if (-not [string]::IsNullOrWhiteSpace($osVal)) { return $osVal }
    return ''
}

$WebAppUrl = Resolve-Setting -ParamValue $WebAppUrl -Key 'SHEET_WEBAPP_URL'
$Secret    = Resolve-Setting -ParamValue $Secret    -Key 'SHEET_WEBHOOK_SECRET'

# ---- 設定チェック --------------------------------------------------------
if ([string]::IsNullOrWhiteSpace($WebAppUrl)) {
    throw "Web アプリ URL が未設定です（$EnvFile の SHEET_WEBAPP_URL を設定してください）"
}
if ([string]::IsNullOrWhiteSpace($Secret)) {
    throw "シークレットが未設定です（$EnvFile の SHEET_WEBHOOK_SECRET を設定してください）"
}

Write-Log "=== 開始: スプレッドシート出力 ==="

if (-not (Test-Path $ArticlesFile)) {
    Write-Log "articles.jsonl が存在しないため終了"
    return
}

# ---- 送信済み URL 台帳の読み込み ----------------------------------------
$exported = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
if (Test-Path $StateFile) {
    try {
        $state = Get-Content $StateFile -Raw | ConvertFrom-Json
        if ($state.PSObject.Properties.Name -contains 'exported' -and $state.exported) {
            foreach ($u in $state.exported) { [void]$exported.Add([string]$u) }
        }
    }
    catch { Write-Log "WARN: sheet-state.json の読込に失敗（空として続行）" }
}

# ---- 未送信レコードの抽出 ------------------------------------------------
$candidates = [System.Collections.Generic.List[object]]::new()
foreach ($line in Get-Content $ArticlesFile) {
    if (-not $line.Trim()) { continue }
    try { $a = $line | ConvertFrom-Json } catch { continue }
    if ($exported.Contains([string]$a.url)) { continue }
    $candidates.Add([pscustomobject]@{
        url                 = $a.url
        lastmod             = $a.lastmod
        title               = $a.title
        categories          = @($a.categories)
        tags                = @($a.tags)
        contents_summary_en = $a.contents_summary_en
        contents_summary_jp = $a.contents_summary_jp
        post_text           = $(if ($a.PSObject.Properties.Name -contains 'post_text') { $a.post_text } else { '' })
        fetched_at          = $a.fetched_at
    })
}

if ($candidates.Count -eq 0) {
    Write-Log "送信対象なし（すべて送信済み）"
    Write-Log "=== 完了 ==="
    return
}
Write-Log ("送信対象: {0} 件" -f $candidates.Count)

# ---- Web アプリへ POST（UTF-8・リトライ付き）----------------------------
$payload   = @{ secret = $Secret; articles = $candidates } | ConvertTo-Json -Depth 6
$bodyBytes = [System.Text.Encoding]::UTF8.GetBytes($payload)

$result = $null
for ($attempt = 1; $attempt -le $MaxRetries; $attempt++) {
    try {
        $result = Invoke-RestMethod -Uri $WebAppUrl -Method Post `
            -Body $bodyBytes -ContentType 'application/json; charset=utf-8' `
            -TimeoutSec 60 -MaximumRedirection 5
        break
    }
    catch {
        Write-Log ("WARN: 送信失敗 ({0}/{1}): {2}" -f $attempt, $MaxRetries, $_.Exception.Message)
        if ($attempt -lt $MaxRetries) { Start-Sleep -Seconds ([Math]::Pow(2, $attempt)) }
    }
}
if ($null -eq $result) { throw "送信に失敗しました（リトライ上限）" }

$ok = ($result.PSObject.Properties.Name -contains 'ok') -and $result.ok
if (-not $ok) {
    $errMsg = if ($result.PSObject.Properties.Name -contains 'error') { $result.error } else { '不明な応答' }
    throw "Web アプリがエラーを返しました: $errMsg"
}
Write-Log ("Web アプリ応答: added={0}, skipped={1}" -f $result.added, $result.skipped)

# ---- 送信成功分を台帳へ記録 ---------------------------------------------
foreach ($c in $candidates) { [void]$exported.Add([string]$c.url) }
@{ exported = @($exported); updated_at = (Get-Date).ToString('o') } |
    ConvertTo-Json -Depth 4 | Set-Content -Path $StateFile -Encoding utf8

Write-Log ("台帳更新: 送信済み合計 {0} 件" -f $exported.Count)
Write-Log "=== 完了 ==="
