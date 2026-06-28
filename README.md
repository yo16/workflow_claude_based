# workflow_claude_based

techfundingnews.com の新着記事を日次で収集し、英語・日本語の要約を付けて JSONL 台帳に蓄積するワークフロー。
`daily-tasks.ps1` を Windows タスクスケジューラ等で定期実行することを想定しています。

## アーキテクチャ

安定性を重視し、「機械的な処理は PowerShell」「判断が必要な要約だけ Claude」に分担した 2 段構成です。

```
daily-tasks.ps1（定期実行のエントリポイント）
 ├─ ① scripts/Get-NewArticles.ps1   … PowerShell が記事を取得・構造化 → data/pending.jsonl
 └─ ② claude -p（docs/task.md の手順）… Claude が要約2本を生成 → data/articles.jsonl
```

- 取得・解析・重複排除といった決定論的な処理を PowerShell に固定することで、実行環境（言語ランタイム等）に依存せず安定して動きます。
- Claude が担当するのはファイルの読み書きと要約生成のみで、`--allowedTools "Read,Write,Edit"` の最小権限・非対話モードで実行します。

## ディレクトリ構成

| パス | 役割 |
|---|---|
| `daily-tasks.ps1` | ランチャー。①を実行後、②を `claude -p` で起動 |
| `scripts/Get-NewArticles.ps1` | 決定論スクレイパー。サイトマップ→新着URL差分→REST APIで構造化取得 |
| `docs/task.md` | ②要約パートの手順書（入力・手順・要約仕様・最終スキーマ） |
| `data/articles.jsonl` | 確定台帳（1記事＝1行。重複排除キーは `url`） |
| `data/pending.jsonl` | 要約待ちの一時ファイル（②処理後に空になる） |
| `data/state.json` | 前回実行時刻（`last_run`）。次回の対象サイトマップ選択に使用 |
| `output/<日付>.md` | 実行レポート |
| `logs/<日付>-scrape.log` / `logs/<日付>-error.log` | ①のログ／②のエラーログ |

## 処理の流れ

### ① scripts/Get-NewArticles.ps1（取得・構造化）

1. `sitemap_index.xml` を取得。
2. 番号付き `post-sitemapN.xml`（N≥2）のみを対象に、`lastmod` で取得対象のサブサイトマップを選択。
   - 番号なし `post-sitemap.xml` は `/latest-news/` により `lastmod` が毎日更新されるため除外。
   - 初回（`state.json` 無し）は最新の1ファイルのみ。
3. 対象内の URL を収集し、`articles.jsonl` / `pending.jsonl` に未登録の URL だけを新着として抽出。
4. 新着を `lastmod` 降順で最大 `MaxPerRun`（既定 30）件に制限（超過分は次回実行で回収）。
5. 各記事を WordPress REST API（`/wp-json/wp/v2/posts?slug=...&_embed=1`）から構造化取得し、`data/pending.jsonl` に追記。
   - リクエスト間に 1.0〜2.0 秒の待機（固定＋ランダム）とリトライを挟む。
6. `state.json` の `last_run` を更新。

### ② claude -p（docs/task.md の手順で要約）

1. `data/pending.jsonl` を読む（空なら新着なしとしてレポートのみ）。
2. 各記事の本文（`source_text`）を入力に、`contents_summary_en` と `contents_summary_jp` を生成。
3. `source_text` を除いた1行を `data/articles.jsonl` に追記（既存 `url` はスキップ＝冪等）。
4. `data/pending.jsonl` を空にし、`output/<日付>.md` にレポートを書く。

## データスキーマ（`data/articles.jsonl`、1記事＝1行）

```json
{
  "url": "https://techfundingnews.com/...",
  "lastmod": "2026-06-24T15:19:47+00:00",
  "title": "...",
  "categories": ["funding", "fintech"],
  "tags": ["amsterdam", "europe", "fintech"],
  "image": "https://techfundingnews.com/wp-content/uploads/.../xxx.jpg",
  "contents_summary_en": "...",
  "contents_summary_jp": "...",
  "fetched_at": "2026-06-26T00:30:33+09:00"
}
```

- `categories` / `tags` は記事自身のタクソノミーのスラッグ（REST API から取得）。
- `lastmod` はサイトマップ原文（UTC）をそのまま保持。

## 要約仕様（`docs/task.md` に準拠）

- 本文に書かれた事実のみを使用し、推測・誇張・捏造をしない。不明な要素は省略。
- 金額・バリュエーション・ラウンド名・投資家名は原文の数値／表記を保持。
- `contents_summary_en`: 2〜4文、約 60〜100 words。
- `contents_summary_jp`: 2〜4文、約 120〜200 字。企業名・投資家名はラテン文字のまま、金額は原文表記（例: `€500 million`、`$28M`）。

## 実行方法

手動実行:

```powershell
pwsh -NoProfile -File .\daily-tasks.ps1
```

タスクスケジューラのアクション例（PowerShell 7 が必須）:

```
pwsh.exe -NoProfile -File "D:\Public\github\yo16\workflow_claude_based\daily-tasks.ps1"
```

件数を絞って①だけ試す場合:

```powershell
pwsh -NoProfile -File .\scripts\Get-NewArticles.ps1 -MaxPerRun 2
```

## 動作要件

- PowerShell 7+（`scripts/Get-NewArticles.ps1` は `#requires -Version 7.0`）
- Claude Code CLI（`claude`）が認証済みで PATH 上にあること
- インターネット接続（techfundingnews.com のサイトマップ／REST API へアクセス）
