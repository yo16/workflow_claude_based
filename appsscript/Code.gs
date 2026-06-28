/**
 * techfundingnews 要約データ受信＋Buffer承認管理用 Web アプリ（コンテナバインド）
 *
 * 配置: 出力先スプレッドシートの「拡張機能 > Apps Script」にこの内容を貼り付ける。
 * デプロイ: 「デプロイ > 新しいデプロイ > ウェブアプリ」
 *   - 実行するユーザー: 自分 / アクセスできるユーザー: 全員
 *   発行された /exec の URL を Export-ToSheet.env / Post-ToBuffer.env の SHEET_WEBAPP_URL に設定。
 *
 * 列レイアウト（A〜K）:
 *   A fetched_at / B lastmod / C title / D url / E categories / F tags /
 *   G contents_summary_en / H contents_summary_jp /
 *   I post_text(投稿用文面・既定=H) / J buffer_approve(チェックボックス) / K buffer_status
 *
 * doPost の action（JSON body の "action"。省略時は append）:
 *   - "append"      : ③ Export-ToSheet が記事を追記（I=Hの写し、Jにチェックボックス付与）
 *                     body: { secret, articles:[ {url,lastmod,title,categories[],tags[],
 *                              contents_summary_en,contents_summary_jp,fetched_at}, ... ] }
 *   - "getApproved" : ④ Post-ToBuffer が承認済み未投稿行を取得
 *                     body: { secret, action:"getApproved" } → { ok, items:[{url,text}] }
 *   - "markPosted"  : ④ が投稿成功分の K(buffer_status) を更新
 *                     body: { secret, action:"markPosted", results:[{url,status}] } → { ok, marked }
 */

// ▼ 必ず長いランダムな合言葉に変更し、PowerShell 側の Secret と一致させること
const SECRET = 'CHANGE_ME_to_a_long_random_secret';

// 書き込み先タブ名
const SHEET_NAME = 'articles';

// 列の順序（PowerShell 側・各列処理と一致させること）
const HEADER = [
  'fetched_at', 'lastmod', 'title', 'url',
  'categories', 'tags', 'contents_summary_en', 'contents_summary_jp',
  'post_text', 'buffer_approve', 'buffer_status'
];

// 1始まりの列番号
const URL_COL       = 4;  // D
const POST_TEXT_COL = 9;  // I
const APPROVE_COL   = 10; // J
const STATUS_COL    = 11; // K

function doPost(e) {
  const lock = LockService.getScriptLock();
  lock.waitLock(30000);
  try {
    if (!e || !e.postData || !e.postData.contents) {
      return json_({ ok: false, error: 'no_body' });
    }
    let payload;
    try {
      payload = JSON.parse(e.postData.contents);
    } catch (err) {
      return json_({ ok: false, error: 'invalid_json' });
    }
    if (payload.secret !== SECRET) {
      return json_({ ok: false, error: 'unauthorized' });
    }

    const sheet = getOrCreateSheet_();
    const action = payload.action || 'append';

    if (action === 'append') {
      return handleAppend_(sheet, payload);
    }
    if (action === 'getApproved') {
      return json_({ ok: true, items: getApprovedRows_(sheet) });
    }
    if (action === 'markPosted') {
      return json_({ ok: true, marked: markPosted_(sheet, payload.results || []) });
    }
    return json_({ ok: false, error: 'unknown_action' });
  } catch (err) {
    return json_({ ok: false, error: String(err) });
  } finally {
    lock.releaseLock();
  }
}

// 疎通確認用: ブラウザで /exec を開くと 200 で応答する
function doGet() {
  return json_({ ok: true, service: 'techfundingnews-sheet-writer' });
}

// ③ 追記: url 基準で未登録の記事を A〜I に追記し、J にチェックボックスを付与
function handleAppend_(sheet, payload) {
  const articles = Array.isArray(payload.articles) ? payload.articles : [];
  const existing = getExistingUrls_(sheet);

  const rows = [];
  const seen = {};
  let skipped = 0;
  for (let i = 0; i < articles.length; i++) {
    const a = articles[i];
    const url = String(a.url || '');
    if (!url || existing[url] || seen[url]) { skipped++; continue; }
    seen[url] = true;
    const jp = a.contents_summary_jp || '';
    const postText = a.post_text || jp;  // I: post_text（無ければ jp にフォールバック）
    rows.push([
      a.fetched_at || '',
      a.lastmod || '',
      a.title || '',
      url,
      toCell_(a.categories),
      toCell_(a.tags),
      a.contents_summary_en || '',
      jp,
      postText
    ]);
  }

  if (rows.length > 0) {
    const startRow = sheet.getLastRow() + 1;
    sheet.getRange(startRow, 1, rows.length, rows[0].length).setValues(rows);
    // J(buffer_approve) を未チェックのチェックボックスにする
    sheet.getRange(startRow, APPROVE_COL, rows.length, 1).insertCheckboxes();
  }

  return json_({ ok: true, added: rows.length, skipped: skipped });
}

// ④ 承認済み未投稿行（J=TRUE かつ K 空）を {url, text(=I)} で返す
function getApprovedRows_(sheet) {
  const last = sheet.getLastRow();
  if (last < 2) { return []; }
  const values = sheet.getRange(2, 1, last - 1, HEADER.length).getValues();
  const out = [];
  for (let i = 0; i < values.length; i++) {
    const row = values[i];
    const approved = row[APPROVE_COL - 1] === true;
    const status = String(row[STATUS_COL - 1] || '');
    const url = String(row[URL_COL - 1] || '');
    const text = String(row[POST_TEXT_COL - 1] || '');
    if (approved && status === '' && url && text) {
      out.push({ url: url, text: text });
    }
  }
  return out;
}

// ④ 投稿成功分の K(buffer_status) を更新（url で行を特定）
function markPosted_(sheet, results) {
  const last = sheet.getLastRow();
  if (last < 2 || !results.length) { return 0; }
  const urls = sheet.getRange(2, URL_COL, last - 1, 1).getValues();
  const rowByUrl = {};
  for (let i = 0; i < urls.length; i++) {
    const u = String(urls[i][0] || '');
    if (u) { rowByUrl[u] = i + 2; }
  }
  let n = 0;
  for (let j = 0; j < results.length; j++) {
    const r = results[j];
    const row = rowByUrl[String(r.url || '')];
    if (row) {
      sheet.getRange(row, STATUS_COL).setValue(String(r.status || 'posted'));
      n++;
    }
  }
  return n;
}

function getOrCreateSheet_() {
  const ss = SpreadsheetApp.getActiveSpreadsheet();
  let sheet = ss.getSheetByName(SHEET_NAME);
  if (!sheet) {
    sheet = ss.insertSheet(SHEET_NAME);
  }
  if (sheet.getLastRow() === 0) {
    sheet.getRange(1, 1, 1, HEADER.length).setValues([HEADER]);
    sheet.setFrozenRows(1);
  }
  return sheet;
}

function getExistingUrls_(sheet) {
  const map = {};
  const last = sheet.getLastRow();
  if (last < 2) { return map; }
  const values = sheet.getRange(2, URL_COL, last - 1, 1).getValues();
  for (let i = 0; i < values.length; i++) {
    const u = String(values[i][0] || '');
    if (u) { map[u] = true; }
  }
  return map;
}

function toCell_(v) {
  if (Array.isArray(v)) { return v.join(', '); }
  return v == null ? '' : String(v);
}

function json_(obj) {
  return ContentService
    .createTextOutput(JSON.stringify(obj))
    .setMimeType(ContentService.MimeType.JSON);
}
