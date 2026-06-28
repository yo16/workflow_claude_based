#requires -Version 7.0
<#
.SYNOPSIS
    techfundingnews.com から新着記事を発見し、構造化データを pending.jsonl へ出力する
    決定論的スクレイパー（Claude を介さない安定処理パート）。

.DESCRIPTION
    処理の流れ:
      1. sitemap_index.xml を取得
      2. 番号付き post-sitemapN.xml（N>=2）だけを抽出し、lastmod で対象を選択
         （番号なし post-sitemap.xml は /latest-news/ により毎日 lastmod が更新される“罠”のため除外）
      3. 対象サブサイトマップ内の URL を収集
      4. articles.jsonl / pending.jsonl に未登録の URL のみを「新着」とみなす（URL 重複排除）
      5. 新着を lastmod 降順で最大 MaxPerRun 件に制限（超過分は次回実行で回収。上限到達はログに明記）
      6. 各記事は WordPress REST API から title/categories/tags/image/本文を構造化取得
         （HTML パースより改修耐性が高い。タグ/カテゴリはその記事自身のものだけを取得）
      7. リクエスト間に待機（固定 + ランダムジッタ）とリトライを挟む
      8. 結果を pending.jsonl に追記し、state.json の last_run を更新

    要約（contents_summary_en / contents_summary_jp）はこのスクリプトでは付与しない。
    後段で Claude（docs/task.md）が pending.jsonl を読んで要約を生成し、articles.jsonl へ確定させる。

.NOTES
    出力 1 行（pending.jsonl）のスキーマ:
      url, lastmod, title, categories[], tags[], image,
      contents_summary_en(=null), contents_summary_jp(=null), source_text, fetched_at
#>
[CmdletBinding()]
param(
    [string]$BaseUrl          = 'https://techfundingnews.com',
    [string]$DataDir          = (Join-Path (Split-Path $PSScriptRoot -Parent) 'data'),
    [string]$LogDir           = (Join-Path (Split-Path $PSScriptRoot -Parent) 'logs'),
    [int]   $MaxPerRun        = 30,
    [double]$BaseDelaySeconds = 1.0,
    [int]   $JitterMaxMs      = 1000,
    [int]   $MaxRetries       = 3
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# ---- パス・定数 -----------------------------------------------------------
$ArticlesFile = Join-Path $DataDir 'articles.jsonl'
$PendingFile  = Join-Path $DataDir 'pending.jsonl'
$StateFile    = Join-Path $DataDir 'state.json'
$UA           = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Safari/537.36'

New-Item -ItemType Directory -Force -Path $DataDir | Out-Null
New-Item -ItemType Directory -Force -Path $LogDir  | Out-Null
$LogFile = Join-Path $LogDir ((Get-Date -Format 'yyyy-MM-dd') + '-scrape.log')

# ---- ヘルパー -------------------------------------------------------------
function Write-Log {
    param([string]$Message)
    $line = '[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    Write-Host $line
    Add-Content -Path $LogFile -Value $line -Encoding utf8
}

function Wait-Polite {
    # 固定待機 + 0〜JitterMaxMs ミリ秒のランダム待機（合計 1.0〜2.0 秒）
    Start-Sleep -Seconds $BaseDelaySeconds
    if ($JitterMaxMs -gt 0) {
        Start-Sleep -Milliseconds (Get-Random -Maximum $JitterMaxMs)
    }
}

function Invoke-Http {
    # 取得した生テキストを返す。失敗時は指数バックオフでリトライ。
    param([string]$Url)
    for ($attempt = 1; $attempt -le $MaxRetries; $attempt++) {
        try {
            $resp = Invoke-WebRequest -Uri $Url -UserAgent $UA -TimeoutSec 30 -MaximumRedirection 5
            return $resp.Content
        }
        catch {
            Write-Log ("WARN: 取得失敗 ({0}/{1}) {2} : {3}" -f $attempt, $MaxRetries, $Url, $_.Exception.Message)
            if ($attempt -lt $MaxRetries) { Start-Sleep -Seconds ([Math]::Pow(2, $attempt)) }
        }
    }
    throw "取得失敗（リトライ上限）: $Url"
}

# ---- 1. サイトマップインデックス取得・対象選択 ----------------------------
Write-Log "=== 開始: 新着記事の取得 ==="
$indexUrl = "$BaseUrl/sitemap_index.xml"
[xml]$index = Invoke-Http $indexUrl
Wait-Polite

# 番号付き post-sitemapN.xml のみ（N>=2。番号なしは最古かつ lastmod が毎日更新される罠）
$postMaps = foreach ($s in $index.sitemapindex.sitemap) {
    if ($s.loc -match 'post-sitemap(\d+)\.xml$') {
        [pscustomobject]@{
            Loc     = $s.loc
            N       = [int]$Matches[1]
            LastMod = [datetime]$s.lastmod
        }
    }
}
if (-not $postMaps) { throw "post-sitemapN.xml が見つかりません（サイト構造変更の可能性）" }

# last_run を読み、それ以降に更新されたサブサイトマップを選択。初回は最大 N のみ（前進）。
$lastRun = $null
if (Test-Path $StateFile) {
    $state = Get-Content $StateFile -Raw | ConvertFrom-Json
    if ($state.PSObject.Properties.Name -contains 'last_run' -and $state.last_run) {
        $lastRun = [datetime]$state.last_run
    }
}

if ($null -eq $lastRun) {
    $selected = @($postMaps | Sort-Object N -Descending | Select-Object -First 1)
    Write-Log ("初回実行: 最新サブサイトマップのみ対象 -> {0}" -f $selected[0].Loc)
}
else {
    # 境界（ロールオーバー）での取りこぼし防止に 1 日のマージンを取る
    $margin   = $lastRun.AddDays(-1)
    $selected = @($postMaps | Where-Object { $_.LastMod -ge $margin })
    if (-not $selected) {
        $selected = @($postMaps | Sort-Object N -Descending | Select-Object -First 1)
    }
    Write-Log ("last_run={0:o} 以降の対象: {1} 件" -f $lastRun, $selected.Count)
}

# ---- 2. 対象サブサイトマップから URL を収集 ------------------------------
$candidates = [System.Collections.Generic.List[object]]::new()
foreach ($sm in $selected) {
    [xml]$doc = Invoke-Http $sm.Loc
    Wait-Polite
    foreach ($u in $doc.urlset.url) {
        $candidates.Add([pscustomobject]@{
            Url        = [string]$u.loc
            LastMod    = [datetime]$u.lastmod   # 並べ替え用（内部のみ）
            LastModRaw = [string]$u.lastmod     # 出力用：サイトマップ原文（UTC）をそのまま保持
        })
    }
}
Write-Log ("候補 URL: {0} 件" -f $candidates.Count)

# ---- 3. 既知 URL を読み込み（articles + pending）-------------------------
$known = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
foreach ($file in @($ArticlesFile, $PendingFile)) {
    if (Test-Path $file) {
        foreach ($line in Get-Content $file) {
            if ($line.Trim()) {
                try { [void]$known.Add((ConvertFrom-Json $line).url) } catch { }
            }
        }
    }
}

# ---- 4. 新着抽出（lastmod 降順・URL 重複排除・上限）----------------------
$seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
$new  = foreach ($c in ($candidates | Sort-Object LastMod -Descending)) {
    if (-not $known.Contains($c.Url) -and $seen.Add($c.Url)) { $c }
}
$new      = @($new)
$newCount = $new.Count
Write-Log ("新着 URL: {0} 件" -f $newCount)

if ($newCount -gt $MaxPerRun) {
    Write-Log ("INFO: 上限 {0} 件のみ処理（残り {1} 件は次回実行で回収）" -f $MaxPerRun, ($newCount - $MaxPerRun))
    $new = @($new | Select-Object -First $MaxPerRun)
}

# ---- 5. 各記事を REST API で構造化取得 -----------------------------------
$written = 0
foreach ($item in $new) {
    $slug = ($item.Url.TrimEnd('/') -split '/')[-1]
    $api  = "$BaseUrl/wp-json/wp/v2/posts?slug=$slug&_embed=1"

    try {
        $posts = Invoke-Http $api | ConvertFrom-Json
    }
    catch {
        Write-Log ("WARN: REST 取得失敗 slug={0}" -f $slug)
        Wait-Polite
        continue
    }
    Wait-Polite

    $post = @($posts)[0]
    if ($null -eq $post) {
        Write-Log ("WARN: REST に該当記事なし slug={0}" -f $slug)
        continue
    }

    # タクソノミー（この記事自身のカテゴリ・タグのスラッグ）
    $flatTerms = [System.Collections.Generic.List[object]]::new()
    if ($post._embedded -and $post._embedded.PSObject.Properties.Name -contains 'wp:term') {
        foreach ($group in $post._embedded.'wp:term') {
            foreach ($t in @($group)) { $flatTerms.Add($t) }
        }
    }
    $categories = @($flatTerms | Where-Object { $_.taxonomy -eq 'category'  } | ForEach-Object { [string]$_.slug })
    $tags       = @($flatTerms | Where-Object { $_.taxonomy -eq 'post_tag' } | ForEach-Object { [string]$_.slug })

    # アイキャッチ画像
    $image = ''
    if ($post._embedded -and $post._embedded.PSObject.Properties.Name -contains 'wp:featuredmedia') {
        $fm = @($post._embedded.'wp:featuredmedia')[0]
        if ($fm -and $fm.PSObject.Properties.Name -contains 'source_url' -and $fm.source_url) {
            $image = [string]$fm.source_url
        }
    }

    # タイトル・本文（HTML を除去してプレーンテキスト化）
    $title = [System.Net.WebUtility]::HtmlDecode(($post.title.rendered -replace '<[^>]+>', '')).Trim()
    $bodyHtml = if ($post.content.rendered) { $post.content.rendered } else { $post.excerpt.rendered }
    $bodyText = [System.Net.WebUtility]::HtmlDecode(($bodyHtml -replace '<[^>]+>', ' ')) -replace '\s+', ' '
    $bodyText = $bodyText.Trim()
    if ($bodyText.Length -gt 8000) { $bodyText = $bodyText.Substring(0, 8000) }

    $record = [ordered]@{
        url                 = $item.Url
        lastmod             = $item.LastModRaw
        title               = $title
        categories          = $categories
        tags                = $tags
        image               = $image
        contents_summary_en = $null
        contents_summary_jp = $null
        source_text         = $bodyText
        fetched_at          = (Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz')
    }

    ($record | ConvertTo-Json -Compress -Depth 6) | Add-Content -Path $PendingFile -Encoding utf8
    $written++
    Write-Log ("OK: {0}" -f $item.Url)
}

# ---- 6. 状態更新・サマリ -------------------------------------------------
@{ last_run = (Get-Date).ToString('o') } | ConvertTo-Json | Set-Content -Path $StateFile -Encoding utf8
Write-Log ("=== 完了: {0} 件を pending.jsonl に追記 ===" -f $written)
