# MuseDock v0.21.1 → v0.21.2 變更說明

**主題：修復「前台按 ⌘1/⌘2 完全不能切換帳號」。根因是「輸入框放行」邏輯方向反了——移除它，回到 Chrome 式「無視輸入框焦點照樣切」。**

---

## 0. 一句話總結

v0.21 把熱鍵改成 Chrome 式 `⌘1–9` 時，同時加了「焦點在輸入框就放行不切」的判斷。
但 Muse 是聊天 App，輸入框（composer）幾乎**永遠聚焦**，導致這個放行判斷每次都命中，
熱鍵在前台形同虛設。v0.21.2 移除放行判斷：前台 `⌘n` 一律切換，不管輸入框有没有焦點。

---

## 1. 為什麼「輸入框放行」是錯的

追根究底，是對需求的誤解：

| | 原意（正確） | v0.21 的誤解 |
|---|---|---|
| 使用者回報 | 「⌘1/⌘2 在輸入框裡按了**沒反應**」= 期望在輸入框裡也能切 | 理解成「輸入框裡要**放行不切**，不打斷打字」 |
| Chrome 實際行為 | `⌘1–9` 在網址列、頁面輸入框裡按**照樣切分頁** | 誤以為 Chrome 會在輸入框放行 |

更致命的是 Muse 的輸入框是全域聚焦的：

- `scheduleComposerFocus` 在頁面載入後**主動把 DOM 焦點放回 composer**；
- 聊天應用的日常狀態就是「游標停在輸入框」；
- 因此 `probeFocus` 幾乎永遠回 `input:…` → 每次都放行 → **前台熱鍵 100% 失效**。

先前幾輪（v0.21.1 的同步 `isEditing`、改選單 keyEquivalent、改 Carbon 全域熱鍵）
都在解決「按鍵收不到 / 競態 / 激活」，但真正的攔路虎其實是最後這層放行判斷——
所以怎麼修都「還是不能切」。

---

## 2. 改了什麼

### 2.1 `selectBySlot(_:)` — 熱鍵入口移除放行

```swift
func selectBySlot(_ n: Int) {
    guard NSApp.isActive else { return }   // 僅前台；非前台把 ⌘n 還給別的 App
    performSlotSwitch(n)                    // 直接切，不再問 DOM 焦點
}
```

- 移除 `probeFocus { focus in if focus.hasPrefix("input:") { return } ... }`。
- 拆出 `performSlotSwitch(n)` 純切換，供自測直接呼叫。
- 保留 `NSApp.isActive` 判斷 —— 「僅前台生效」的 Chrome 式語意不變，
  MuseDock 在背景時不搶別的 App 的 `⌘1–9`。

### 2.2 `switchTo(_:)` — 選單切換也移除放行

```swift
@objc func switchTo(_ sender: NSMenuItem) {
    select(sender.tag)   // 直接切
}
```

選單項目是使用者明確點選，原本就不該被輸入框焦點攔下。

### 2.3 `hotKeySelfTest` — 自測改成驗證「輸入框有焦點仍切換」

| 段 | v0.21.1 | v0.21.2 |
|---|---|---|
| #1 | 焦點在 body → 切 | 正常切到 slot n |
| #2 | 注入 contenteditable → **放行不切** | 注入 contenteditable 並聚焦 → **照樣切** |

### 2.4 熱鍵implementation：Carbon 全域熱鍵（v0.21.1→v0.21.2 期間的演進保留）

這段期間熱鍵底層歷經數次調整，最終定案為 **Carbon `RegisterEventHotKey`（全域，始終註冊）**
+ 回呼檢查 `NSApp.isActive`：

- `GlobalHotKeys` 類：`InstallEventHandler` + `RegisterEventHotKey` 註冊 `⌘1–9`（signature `MUSD`）。
- 始終註冊、不在 resign 時註銷 —— 因為 macOS 14 協作式激活讓 App 的 active/resign 反覆橫跳，
  若跟著註銷，熱鍵會一起失效。
- 用全域熱鍵是為了解決「本地監視器 / 選單 keyEquivalent 都要 App 是 key app 才收得到按鍵，
  而 macOS 14 上背景啟動的 App 無法可靠 `activate`」的問題。
- `activateApp()` 去掉 `.activateIgnoringOtherApps`（它正是觸發 macOS 14 激活拒絕、造成
  active/resign 反覆的原因），改為溫和請求。

---

## 3. 驗證

### 自測（`MUSE_HOTKEY_TEST=1`）

```
HOTKEY_TEST#1 slot=2 before=帳號 1 after=帳號 2 result=PASS（正常切換）
HOTKEY_TEST#2 inject=focused focus=input slot=1 after=帳號 1 result=PASS（輸入框有焦點仍切換）
```

### 真實環境（CGEvent 注入 ⌘2 / ⌘1，全程不點空白）

- ⌘2 → `WEBVIEW rebuilt name=良賢`（切到 slot 2）✅
- ⌘1 → `FOCUS name=Grass`（切回 slot 1）✅

關鍵：這次**刻意不先點空白**，模擬日常「輸入框一直聚焦」的狀態 —— 依然正常切換。
這正是 v0.21.1 做不到、v0.21.2 修好的核心場景。

---

## 4. 使用者可見行為

| 場景 | v0.21.1 | v0.21.2 |
|---|---|---|
| MuseDock 前台、焦點在空白處按 ⌘1/⌘2 | 切換 | 切換 |
| MuseDock 前台、焦點在輸入框按 ⌘1/⌘2 | **沒反應**（被放行） | **切換** ✅ |
| MuseDock 背景按 ⌘1/⌘2 | 不響應（還給別的 App） | 不響應（還給別的 App） |

---

## 5. 符號表

| 位置 | 變動 |
|---|---|
| `GlobalHotKeys`（main.swift:691） | Carbon 全域熱鍵類，`⌘1–9` 始終註冊 |
| `selectBySlot(_:)` | 移除 `probeFocus` 放行；保留 `NSApp.isActive` |
| `performSlotSwitch(_:)` | 新增：純切換，供自測呼叫 |
| `switchTo(_:)` | 移除放行，直接 `select` |
| `hotKeySelfTest` | 兩段都改為驗證「照樣切換」 |
| `activateApp()` | 去掉 `.activateIgnoringOtherApps` |
| `build.sh` | `CFBundleShortVersionString` 0.21 → 0.21.2 |
