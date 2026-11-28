# MuseDock v0.20 → v0.21 變更說明

**主題：熱鍵從「全域 `⇧⌘1–9`」改成「僅前台 `⌘1–9`」，並支援「輸入框內放行」。**

---

## 0. 符號表

| 位置 | 新增 / 變更 | 說明 |
|---|---|---|
| `main.swift:682` | `HotKeys` 類重寫 | 移除 Carbon `RegisterEventHotKey`，改用 `NSEvent.addLocalMonitorForEvents(matching: .keyDown)` |
| `main.swift:707` | keyCode 解析 | `kVK_ANSI_1`(18) 起算 0–8，對應 `⌘1…⌘9`；只認 `.command` 單獨按下（排除 shift/option/control） |
| `main.swift:939` | `hotKeys.onPress` | 攔下 `⌘n` 後先 `probeFocus`，焦點在輸入框就 return（放行），否則 `selectHotKey(n)` |
| `main.swift:1922` | 帳號選單項 | `keyEquivalent` 清空、標題手動補 `⌘n`，避免 NSMenu 搶在監視器前處理 |
| `main.swift:1528` | `hotKeySelfTest` | 兩段自檢：① body 焦點 → 切帳號 ② 注入 contenteditable → 放行不切 |
| `main.swift:3121` | `MUSE_HOTKEY_TEST` | 環境變數，觸發熱鍵自檢 |

---

## 1. 為什麼要改

三個動機：

1. **習慣一致**：Chrome 切分頁是 `⌘1–9`，不是 `⇧⌘1–9`。多一個 Shift 每次都要想一下。
2. **不要誤搶**：全域熱鍵在任何 App 都搶得到 `⇧⌘n`，可能跟別的 App 的快捷鍵打架。
   Chrome 式的 `⌘n` 本來就只在「Chrome 前台」時有用，本地監視器正好符合這個語意。
3. **輸入框放行**：全域熱鍵收不到「DOM 焦點在不在輸入框」的訊息，只能無腦搶。
   本地監視器可以在攔下 `⌘n` 後先問 WebView 的 DOM 焦點，在輸入框裡就放行。

## 2. 實作取捨

### 2.1 為什麼不是「改 Carbon 的修飾鍵」就好

Carbon `RegisterEventHotKey` 可以改成 `cmdKey`（去掉 shift），但它的本質還是**全域熱鍵**，
會在「任何 App 前台」時搶 `⌘1`。這跟「Chrome 式、僅前台生效」的目標衝突，而且它拿不到
DOM 焦點資訊，做不了「輸入框放行」。所以必須換成 `NSEvent` 本地監視器。

### 2.2 本地監視器 vs 全域熱鍵的差別

| | Carbon 全域熱鍵 | `NSEvent` 本地監視器 |
|---|---|---|
| 生效範圍 | 任何 App 前台 | 只有 MuseDock 前台 |
| 拿得到 DOM 焦點？ | 否 | 是（攔下後可 `probeFocus`） |
| 需要輔助使用權限 | 否 | 否 |
| 按鍵語意 | 搶走 | 可吞（return nil）或放行（return event） |

### 2.3 選單項的陷阱（坑 23）

「帳號」選單項原本掛 `keyEquivalent: "\(slot)"`（`⌘n`）。但 NSMenu 的
`performKeyEquivalent` 會**先於**本地監視器處理 `⌘n`——如果保留，監視器根本收不到事件，
「輸入框放行」也失效。所以：

- 選單項 `keyEquivalent` 清空（純點擊）
- 標題手動補 `　⌘n` 當純文字提示

**同一個快捷鍵只能有一個主導者：要麼選單、要麼監視器，不能兩個都掛。**

### 2.4 放行的語意

「焦點在輸入框放行」的實作是：本地監視器**吞掉** `⌘n`（return nil），然後 `probeFocus`
異步查焦點——若在輸入框就什麼都不做（不放回事件，因為 `⌘1` 在輸入框裡本來就沒實際作用），
若不在就 `selectHotKey(n)`。吞掉是必要的：不吞掉，`⌘n` 會先送進網頁觸發其他行為，再切帳號，
兩邊都執行。

## 3. 驗證

`MUSE_HOTKEY_TEST=1` 兩段自檢（合成 3 帳號 slot 1/2/3，啟動 slot 1）：

```
HOTKEY_TEST#1 focus=other:BODY slot=2 before=帳號A after=帳號B result=PASS
HOTKEY_TEST#2 inject=focused focus=input:DIV[ce] result=PASS（輸入框內放行不切）
```

- `#1`：焦點在 body（非輸入框）→ `⌘2` → 從「帳號A」切到「帳號B」✅
- `#2`：注入 contenteditable 並聚焦（`focus=input:DIV[ce]`）→ `⌘n` → 放行不切 ✅

基線四步（壞檔保護 / 原子寫 / 鍵盤路徑 / 日誌）全 PASS。

## 4. 影響範圍

| 情境 | v0.20 | v0.21 |
|---|---|---|
| MuseDock 前台按 `⌘1` | 無效（要 `⇧⌘1`） | 切到 1 號 |
| 其他 App 前台按 `⇧⌘1` | 切到 MuseDock 1 號 | 無效（交給該 App） |
| 焦點在輸入框按 `⌘1` | — | 放行，不切 |
| 側邊欄／選單列切帳號 | 照舊 | 照舊 |

**`accounts.json` 格式沒變，不需要重新登入。**
