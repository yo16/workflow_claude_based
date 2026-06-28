#requires -Version 7.0
<#
.SYNOPSIS
    Buffer 投稿ステージ（④）。スプレッドシートで承認(buffer_approve=チェック)された未投稿行を
    Buffer のキューへ addToQueue で登録する。-ListChannels でチャンネル一覧を表示。

.DESCRIPTION
    設定は scripts/Post-ToBuffer.env（KEY=VALUE 形式。優先順位: 引数 > .env > OS環境変数）。
        BUFFER_API_KEY        … Buffer Personal API Key（Settings→API で発行、Bearer 認証）
        BUFFER_CHANNEL_ID     … 投稿先チャンネルID（-ListChannels で取得）
        SHEET_WEBAPP_URL      … ③ Export-ToSheet と同じ Apps Script /exec URL
        SHEET_WEBHOOK_SECRET  … ③ と同じ Code.gs の SECRET

    通常モード: Apps Script から承認済み未投稿行(getApproved)を取得 → Buffer createPost(addToQueue)
                → 成功分を markPosted でシートに反映（K列 buffer_status）。二重投稿しない（冪等）。
    -ListChannels: Buffer のチャンネル一覧（id/name/service）を表示。

.NOTES
    Buffer は GraphQL（https://api.buffer.com, POST, Authorization: Bearer）。
    シート読み書きは Apps Script 経由（doPost action=getApproved / markPosted）。
#>
[CmdletBinding()]
param(
    [switch]$ListChannels,
    [string]$BufferApiKey,
    [string]$ChannelId,
    [string]$WebAppUrl,
    [string]$Secret,
    [string]$EnvFile    = (Join-Path $PSScriptRoot 'Post-ToBuffer.env'),
    [string]$LogDir     = (Join-Path (Split-Path $PSScriptRoot -Parent) 'logs'),
    [int]   $MaxRetries = 3
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

New-Item -ItemType Directory -Force -Path $LogDir | Out-Null
$LogFile = Join-Path $LogDir ((Get-Date -Format 'yyyy-MM-dd') + '-buffer.log')

function Write-Log {
    param([string]$Message)
    $line = '[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    Write-Host $line
    Add-Content -Path $LogFile -Value $line -Encoding utf8
}

# ---- 設定の解決（引数 > .env > OS環境変数）-------------------------------
$envVars = @{}
if (Test-Path $EnvFile) {
    foreach ($line in Get-Content $EnvFile) {
        $t = $line.Trim()
        if (-not $t -or $t.StartsWith('#')) { continue }
        $idx = $t.IndexOf('=')
        if ($idx -lt 1) { continue }
        $key = $t.Substring(0, $idx).Trim()
        $val = $t.Substring($idx + 1).Trim()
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
$BufferApiKey = Resolve-Setting -ParamValue $BufferApiKey -Key 'BUFFER_API_KEY'
$ChannelId    = Resolve-Setting -ParamValue $ChannelId    -Key 'BUFFER_CHANNEL_ID'
$WebAppUrl    = Resolve-Setting -ParamValue $WebAppUrl     -Key 'SHEET_WEBAPP_URL'
$Secret       = Resolve-Setting -ParamValue $Secret        -Key 'SHEET_WEBHOOK_SECRET'

$BufferEndpoint = 'https://api.buffer.com'

# ---- Buffer GraphQL 呼び出し（Bearer・リトライ付き）---------------------
function Invoke-BufferGraphQL {
    param([string]$Query, [hashtable]$Variables)
    if ([string]::IsNullOrWhiteSpace($BufferApiKey)) { throw 'BUFFER_API_KEY 未設定（Post-ToBuffer.env）' }
    $payload = @{ query = $Query }
    if ($Variables) { $payload.variables = $Variables }
    $bytes = [System.Text.Encoding]::UTF8.GetBytes(($payload | ConvertTo-Json -Depth 8))
    for ($attempt = 1; $attempt -le $MaxRetries; $attempt++) {
        try {
            $resp = Invoke-RestMethod -Uri $BufferEndpoint -Method Post `
                -Headers @{ Authorization = "Bearer $BufferApiKey" } `
                -Body $bytes -ContentType 'application/json; charset=utf-8' -TimeoutSec 60
            if (($resp.PSObject.Properties.Name -contains 'errors') -and $resp.errors) {
                throw "Buffer GraphQL error: $(($resp.errors | ConvertTo-Json -Compress))"
            }
            return $resp.data
        }
        catch {
            Write-Log ("WARN: Buffer通信失敗 ({0}/{1}): {2}" -f $attempt, $MaxRetries, $_.Exception.Message)
            if ($attempt -lt $MaxRetries) { Start-Sleep -Seconds ([Math]::Pow(2, $attempt)) } else { throw }
        }
    }
}

# ---- Apps Script（シート）アクション呼び出し ----------------------------
function Invoke-SheetAction {
    param([string]$Action, [hashtable]$Extra)
    if ([string]::IsNullOrWhiteSpace($WebAppUrl) -or [string]::IsNullOrWhiteSpace($Secret)) {
        throw 'SHEET_WEBAPP_URL / SHEET_WEBHOOK_SECRET 未設定（Post-ToBuffer.env）'
    }
    $obj = @{ secret = $Secret; action = $Action }
    if ($Extra) { foreach ($p in $Extra.GetEnumerator()) { $obj[$p.Key] = $p.Value } }
    $bytes = [System.Text.Encoding]::UTF8.GetBytes(($obj | ConvertTo-Json -Depth 6))
    $r = Invoke-RestMethod -Uri $WebAppUrl -Method Post -Body $bytes `
        -ContentType 'application/json; charset=utf-8' -TimeoutSec 60 -MaximumRedirection 5
    if (-not (($r.PSObject.Properties.Name -contains 'ok') -and $r.ok)) {
        $e = if ($r.PSObject.Properties.Name -contains 'error') { $r.error } else { '不明な応答' }
        throw "Apps Script エラー($Action): $e"
    }
    return $r
}

# ===== -ListChannels モード ==============================================
if ($ListChannels) {
    Write-Log '=== チャンネル一覧 ==='
    $orgData = Invoke-BufferGraphQL -Query 'query { account { organizations { id name } } }'
    $orgs = @($orgData.account.organizations)
    if (-not $orgs) { Write-Log '組織が見つかりません'; return }
    foreach ($o in $orgs) {
        Write-Host ''
        Write-Host ("Organization: {0}  (id={1})" -f $o.name, $o.id)
        # organizationId は Buffer 由来の安全な値なのでクエリに直接埋め込む（型不一致回避）
        $q = 'query { channels(input:{organizationId:"' + $o.id + '"}){ id name service } }'
        $chData = Invoke-BufferGraphQL -Query $q
        foreach ($c in @($chData.channels)) {
            Write-Host ("  service={0,-12} name={1,-28} id={2}" -f $c.service, $c.name, $c.id)
        }
    }
    Write-Host ''
    Write-Host '↑ 投稿先(例: service=twitter)の id を Post-ToBuffer.env の BUFFER_CHANNEL_ID に設定してください。'
    return
}

# ===== 通常モード（承認済みを Buffer のキューへ）==========================
Write-Log '=== 開始: Buffer投稿 ==='
if ([string]::IsNullOrWhiteSpace($ChannelId)) {
    throw 'BUFFER_CHANNEL_ID 未設定（-ListChannels で取得して Post-ToBuffer.env に設定）'
}

# 1) 承認済み未投稿行を取得
$approved = Invoke-SheetAction -Action 'getApproved'
$items = @($approved.items)
if ($items.Count -eq 0) {
    Write-Log '承認済みの未投稿行なし'
    Write-Log '=== 完了 ==='
    return
}
Write-Log ("承認済み未投稿: {0} 件" -f $items.Count)

# 2) 各行を Buffer のキューへ addToQueue（text は変数、channelId/enum はクエリ埋め込み）
$mutation = 'mutation($text:String!){ createPost(input:{ text:$text, channelId:"' + $ChannelId + '", schedulingType:automatic, mode:addToQueue }){ ... on PostActionSuccess { post { id dueAt } } ... on MutationError { message } } }'
$results = [System.Collections.Generic.List[object]]::new()
foreach ($it in $items) {
    $text = [string]$it.text
    $url  = [string]$it.url
    if ([string]::IsNullOrWhiteSpace($text)) { Write-Log ("SKIP(空文面): {0}" -f $url); continue }
    try {
        $d = Invoke-BufferGraphQL -Query $mutation -Variables @{ text = $text }
        $cp = $d.createPost
        if (($cp.PSObject.Properties.Name -contains 'message') -and $cp.message) { throw "Buffer: $($cp.message)" }
        $stamp = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
        $results.Add(@{ url = $url; status = $stamp })
        Write-Log ("OK: {0}" -f $url)
    }
    catch {
        Write-Log ("ERROR 投稿失敗: {0} : {1}" -f $url, $_.Exception.Message)
    }
    Start-Sleep -Milliseconds 500
}

# 3) 投稿成功分をシートに反映（K = buffer_status）
if ($results.Count -gt 0) {
    $r = Invoke-SheetAction -Action 'markPosted' -Extra @{ results = $results }
    Write-Log ("markPosted: {0} 件更新" -f $r.marked)
}
Write-Log ("=== 完了: {0} 件投稿 ===" -f $results.Count)
