# タスク指示書（要約パート）

このファイルは `daily-tasks.ps1` の **2段目（要約パート）** で Claude が従う手順書です。

1段目（`scripts/Get-NewArticles.ps1`）が techfundingnews.com から新着記事を取得し、
構造化データを `data/pending.jsonl` に出力済みである前提で動きます。
**あなた（Claude）の担当は、各記事の要約2本（英語・日本語）と X 投稿用の短文（`post_text`）を生成し、`data/articles.jsonl` に確定させることだけ**です。
Web取得・スクレイピングは行いません（1段目で完了済み）。

---

## 入力

- `data/pending.jsonl` … 要約待ちの記事（1行 = 1記事）。各行のスキーマ:
  - `url` / `lastmod` / `title` / `categories[]` / `tags[]` / `image` … 1段目が確定済み。**変更しない**。
  - `contents_summary_en` / `contents_summary_jp` … `null`。**あなたが埋める**。
  - `source_text` … 記事本文のプレーンテキスト。**要約の唯一の入力**。最終出力には含めない。
  - `fetched_at` … 取得時刻。**変更しない**。
- `data/articles.jsonl` … 確定済み記事の台帳（1行 = 1記事）。存在しなければ空とみなす。

## 手順

1. `data/pending.jsonl` を読む。**存在しない、または空**なら、新着なしとして
   `output/<今日の日付>.md` にその旨を記録し、正常終了する。
2. `data/articles.jsonl` の既存 `url` を把握する（重複追記を防ぐため）。
3. `pending.jsonl` の各行について順に:
   1. その `url` が既に `articles.jsonl` に存在すれば**スキップ**（冪等性確保。再実行で二重登録しない）。
   2. 下記「要約仕様」に従い、`source_text` から `contents_summary_en`（基準）を作り、**それを日本語訳した `contents_summary_jp`**、**さらにそれをX向けに要約した `post_text`** を生成する。
   3. `source_text` を**除いた**うえで、生成した3項目（en / jp / post_text）を埋めた1記事を **1行のJSON**（後述スキーマ）として
      `data/articles.jsonl` に**追記**する。`url`/`lastmod`/`title`/`categories`/`tags`/`image`/`fetched_at` は
      pending の値を**そのまま引き継ぐ**（再生成・改変しない）。
4. すべて処理し終えたら `data/pending.jsonl` を**空にする**（次回実行に持ち越さない）。
5. `output/<今日の日付>.md` に結果レポートを書く（処理件数・スキップ件数・追加記事のタイトル一覧）。
6. 途中でエラーが起きたら `logs/<今日の日付>-error.log` に内容を記録する。

> `<今日の日付>` は実行時に渡される `YYYY-MM-DD`（例: `output/2026-06-25.md`）。

---

## 要約仕様

### 共通ルール

- `source_text` に書かれている**事実だけ**を使う。推測・意見・誇張を加えない。
- **金額・バリュエーション・ラウンド名・投資家名**は原文の数値／表記を**正確に保持**する。
- 不明な要素は**省略**する（捏造しない）。
- 含めるべき必須要素（記事にある範囲で）:
  1. 企業名と事業内容
  2. 調達額
  3. ラウンド（Seed / Series A / B …）
  4. リード投資家（＋主要な参加投資家）
  5. 所在地／地域
  - 任意: バリュエーション、資金使途

### `contents_summary_en`（英語・基準サマリー）

- `source_text` を要約。2〜4文、おおむね **60〜100 words**。ニュース調で簡潔に。

### `contents_summary_jp`（日本語・en の翻訳）

- **`contents_summary_en` を日本語に翻訳**したもの（独立の要約ではなく訳）。情報量・内容は en と一致させる。
- 企業名・投資家名は**原綴り（ラテン文字）のまま**。
- 金額は**原文表記**を保持（例: `€500 million`、`$28M`）。

### `post_text`（X〈Twitter〉投稿用・jp をX向けに要約）

- **`contents_summary_jp` をX向けに短く要約**したもの（そのままコピーしない）。最重要点（企業名・調達額・ラウンド・事業の核）を1〜2文で残す。
- **X の上限に収める**。X は「重み付き280」で、日本語などCJK文字は1文字=2、英数字・記号・空白は1でカウントする。
  安全マージンを取り **重み付きで270以内**にする（日本語主体なら概ね120字前後が目安。社名・金額など英数字＝重み1が多い分は長くできる）。
- 企業名・投資家名はラテン文字、金額は原文表記。ハッシュタグ・絵文字・URL は付けない。

---

## `data/articles.jsonl` の最終スキーマ（1行 = 1記事）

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
  "post_text": "...",
  "fetched_at": "2026-06-25T10:49:53+09:00"
}
```

- `source_text` は**含めない**。
- `contents_summary_en` / `contents_summary_jp` / `post_text` 以外のフィールドは pending の値をそのまま引き継ぐ。
