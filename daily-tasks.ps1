cd D:\Public\github\yo16\workflow_claude_based

$today = Get-Date -Format "yyyy-MM-dd"

# === 1) 決定論パート: サイトマップ取得 → 新着記事を REST API で構造化 → data/pending.jsonl 作成 ===
try {
    & "$PSScriptRoot\scripts\Get-NewArticles.ps1"
}
catch {
    Write-Warning "スクレイピング失敗（要約パートは続行）: $($_.Exception.Message)"
}

# === 2) 要約パート: Claude が pending.jsonl を読み、要約2本を生成して data/articles.jsonl へ確定 ===
# Claude の担当はファイルの読み書きのみ。最小権限（Read/Write/Edit）で非対話実行する。
$prompt = @"
今日の日付は $today です。
docs/task.md に書かれた手順に従ってください。
結果は output/$today.md に保存してください。
エラーがあれば logs/$today-error.log に保存してください。
"@
claude -p $prompt --tools "Read,Write,Edit" --allowedTools "Read,Write,Edit"

# === 3) スプレッドシート出力: data/articles.jsonl の未送信分を Google スプレッドシートへ追記 ===
try {
    & "$PSScriptRoot\scripts\Export-ToSheet.ps1"
}
catch {
    Write-Warning "スプレッドシート出力失敗（次回再送）: $($_.Exception.Message)"
}

# === 4) Buffer投稿: シートで承認(buffer_approve)された未投稿行を Buffer のキューへ追加 ===
try {
    & "$PSScriptRoot\scripts\Post-ToBuffer.ps1"
}
catch {
    Write-Warning "Buffer投稿失敗（次回再送）: $($_.Exception.Message)"
}

