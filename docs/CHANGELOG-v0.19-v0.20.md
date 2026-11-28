# MuseDock v0.18 → v0.20 变更说明（合并）

**范围：`git diff v0.18..HEAD` 的 `main.swift` 全部代码改动（9 处，127 行），跨两个版本。**

这一版的主线是「匯入前就拦住重复账号」（P1 1.1），但在手动预演每周自动化流程时，
第一步基线测试就 FAIL 了——照 ROADMAP §2 的规则「基线不过就先修基线」，于是先修基线，
再叠功能。功能发版 v0.19 后，用新模型复查完整 diff，又抓出一个「预检时机」的 UX bug，
修完发 v0.20。三个 commit 分别对应下面三块。

---

## 块 A — 基线修复（让每周自动化能跑通）

> 背景：`sendAction(to: nil)` 从 **key window** 的响应链起算，没有 key window 就无条件回
> false；而 macOS 14 起 `activate(ignoringOtherApps:)` 的参数被忽略，从 shell 直接跑的进程
> 拿不到自行激活权。本机是 macOS 26.6.2，`lsappinfo front` 始终是别的 App，于是
> `window.isKeyWindow` 永远 false——`PASTETEST` 被误判成「贴不上」，而贴上是好的。

### A1. `activateApp()` — 激活改用 macOS 14+ 新 API

```swift
// main.swift:3095
func activateApp() {
    if #available(macOS 14.0, *) {
        NSApp.activate()
    } else {
        NSApp.activate(ignoringOtherApps: true)
    }
}
```

三个调用点（启动、`runIdleTest`、`showWindow`）从 `NSApp.activate(ignoringOtherApps: true)`
统一改成 `activateApp()`。顺带修掉一个真实 bug：以前在别的 App 前面按热键，窗口不会到前面。

### A2. `PASTETEST` 不再依赖 key window

```swift
// main.swift:1425（diff 对比）
- let dispatched = NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: nil)
+ let target = self.window.firstResponder
+ let dispatched = NSApp.sendAction(#selector(NSText.paste(_:)), to: target, from: nil)
```

输出多一栏 `fr=<型别>`（`main.swift:1427`），一眼看出第一响应者是谁（`WKWebView` = 对）。

### A3. `MUSE_KEYTEST` 跑完自退出

```swift
// main.swift:1440
self?.pasteProbe(tag: "keytest") { ok in
    emit("KEYTEST done result=\(ok ? "PASS" : "FAIL")")
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { exit(ok ? 0 : 1) }
}
```

以前自测跑完不退出，ROADMAP 里那行 `… | grep PASTETEST` 永远不返回（只有 `release.sh` 的
`sleep 16; kill` 兜着）。现在 PASS → 退出码 0、FAIL → 1，管道能正常收尾。

---

## 块 B — 匯入前预检重复账号（P1 1.1，v0.19 主功能）

> 背景：`duplicateMap()` 比的是左侧对话标题做的指纹，需要页面真的渲染过才有样本，
> 且要两边都有样本才算得出来。结果「匯入」那一刻零警告，等 ⚠︎ 出现卡片已经两张。
> **匯入当下唯一可靠、成本近乎零的线索是 `profileDir`**（一个 Chrome Profile 目录只会被
> 匯入到一个账号）。

### B1. `Store.peek()` — 只读查询，不产生副作用

```swift
// main.swift:149
static func peek() -> [Account] {
    guard let data = try? Data(contentsOf: file),
          let list = try? JSONDecoder().decode([Account].self, from: data) else { return [] }
    return list
}
```

给命令列预检用：`MUSE_CHROME_LIST` 只是看一眼，不该因为跑一次就补 slot、写种子账号。

### B2. 三个新方法（核心）

```swift
// main.swift:2498 — 这个来源目录有主人吗？
func ownerOf(profileDir dir: String) -> Int? {
    guard !dir.isEmpty else { return nil }
    return accounts.firstIndex { !$0.profileDir.isEmpty && $0.profileDir == dir }
}

// main.swift:2504 — 纯函数，回传 (title, body, confirm) 三段文案
func reimportPrompt(profile p: ChromeProfile, owner: Int, target: Int)
    -> (title: String, body: String, confirm: String) {
    if owner == target {
        return ("「\(p.name)」已經匯入過", "…繼續會用 Chrome 目前的 cookie 覆蓋…", "重新匯入")
    }
    return ("這個 Profile 已經匯入過了", "…會多出一張同一個帳號的卡片…", "仍要新增")
}

// main.swift:2521 — 只负责把文案显示成 NSAlert
func confirmReimport(profile p: ChromeProfile, owner: Int, target: Int) -> Bool {
    let text = reimportPrompt(profile: p, owner: owner, target: target)
    // …alert.messageText = text.title …
    return alert.runModal() == .alertFirstButtonReturn
}
```

文案抽成**纯函数**是关键：`MUSE_IMPORT_PRECHECK` 能断言「该不该问、问什么」，而不必弹窗点按钮。

### B3. 预检插入点（`importChromeProfile` 最前面）

```swift
// main.swift:2565 附近
@objc func importChromeProfile(_ sender: NSMenuItem) {
    guard … else { return }
    let p = chromeProfiles[sender.tag]

    // ── 预检放最前面：在任何写入（含「建立新账号」的 append）之前 ──
    if let owner = ownerOf(profileDir: p.dir) {
        let sameName = accounts.firstIndex { $0.name.lowercased() == p.name.lowercased() }
        let target = sameName ?? owner
        emit("CHROME_PRECHECK dir=\(p.dir) already=\(accounts[owner].slot) target=\(accounts[target].slot)")
        if !confirmReimport(profile: p, owner: owner, target: target) { … return }
    }

    // 同名账号就直接匯进去，否则问一下 …
```

预检放在**解密 cookie 之前**，所以「取消」真的什么都没发生——解密会读 Chrome 的 Keychain
条目，某些机器会跳一次系统提示，不该为被取消的操作跳。

### B4. `MUSE_CHROME_LIST` 多一栏 `already=<slot>`

```swift
// main.swift:3274
let list = ChromeCookies.profiles()
let existing = Store.peek()          // 只读，无副作用
for p in list {
    let owner = existing.first { !$0.profileDir.isEmpty && $0.profileDir == p.dir }
    emit("  \(p.dir) | … | already=\(owner.map { String($0.slot) } ?? "-")")
}
```

`-` = 还没匯入过；数字 = 已经匯入到 ⇧N。

### B5. CLI 匯入 `CHROME_APPLY` 多一栏 `already=<slot>`

```swift
// main.swift:2484
let owner = accounts.firstIndex { !$0.profileDir.isEmpty && $0.profileDir == dir }
emit("CHROME_APPLY dir=\(dir) … already=\(owner.map { String(accounts[$0].slot) } ?? "-")")
```

CLI 匯入同样看得出来是不是重匯。

### B6. 新增 `MUSE_IMPORT_PRECHECK` 命令列入口

```swift
// main.swift:3321 — 用法：MUSE_IMPORT_PRECHECK="Profile 11"
if let dir = ProcessInfo.processInfo.environment["MUSE_IMPORT_PRECHECK"] {
    guard let p = ChromeCookies.profiles().first(where: { $0.dir == dir }) else {
        emit("PRECHECK dir=\(dir) profile=missing"); exit(3)
    }
    guard let owner = controller.ownerOf(profileDir: dir) else {
        emit("PRECHECK dir=\(dir) already=- prompt=none（這個 Profile 還沒匯入過，直接寫入）")
        exit(0)
    }
    let target = controller.accounts.firstIndex { $0.name.lowercased() == p.name.lowercased() } ?? owner
    let text = controller.reimportPrompt(profile: p, owner: owner, target: target)
    emit("PRECHECK dir=\(dir) already=\(…) same=\(owner == target) confirm=\(text.confirm) title=\(text.title)")
    exit(0)
}
```

并入 `READONLY_CLI`（`main.swift:3205`），可与执行中的实例并存、不抢单实例锁。

---

## 块 C — 复查抓出的 UX bug 修复（v0.20）

> 复查 v0.19 完整 diff 时发现：预检排在「目标解析」**之后**，但「建立新账号」分支会
> **立刻 append 一个 `profileDir == p.dir` 的账号并存档**——于是 `ownerOf` 把这个刚建的新
> 账号当成「已有主人」，用户刚点完「建立新账号」又立刻被问「这个 Profile 已经匯入过了」。

### C1. 预检提前到目标解析之前

把块 B3 那段预检从「目标解析之后」挪到 `importChromeProfile` 的**最前面**——任何
`append` / `Store.save()` 之前。这样 `ownerOf` 看到的永远是「匯入动作之前」的账号清单，
不会撞到自己刚建的账号。

### C2. `ownerOf` 统一语义

```swift
// 旧：accounts.firstIndex { $0.profileDir == dir }
// 新：accounts.firstIndex { !$0.profileDir.isEmpty && $0.profileDir == dir }
```

加上 `!profileDir.isEmpty` 守卫，与 `MUSE_CHROME_LIST` 那一栏的判断一致——空 `profileDir`
的账号不算「占用任何来源目录」。

---

## 验证汇总

**基线四步**（坏档保护 / 首次启动原子写 / 键盘路径 16 秒 / 日志异常扫描）——全 PASS。

**`MUSE_IMPORT_PRECHECK` 五种情境**：

```
PRECHECK dir=Profile 11 already=3 owner=Grass 舊卡 target=3 same=true  confirm=重新匯入   # 同名重汇
PRECHECK dir=Profile 11 already=3 owner=Grass 舊卡 target=5 same=false confirm=仍要新增   # 换账号
PRECHECK dir=Default    already=- prompt=none                                            # 没主人
PRECHECK dir=Profile 99 profile=missing                                                  # Profile 不存在
（空 profileDir 的账号不再被误当主人：查任何 Profile 都回 already=-）
```

**键盘路径**：`PASTETEST … dispatched=true key=true fr=WKWebView result=PASS`。

---

## 影响范围对照

| 情境 | v0.18 | v0.20 |
|---|---|---|
| 同一 Profile 匯入两次 | 卡片多一张，等指纹算出来才标 ⚠︎ | 写入前就拦：「这个 Profile 已经匯入过」 |
| 想知道某 Profile 匯入没 | 只能开 App 看卡片 | `MUSE_CHROME_LIST` 每行 `already=<slot>` |
| `MUSE_KEYTEST` 自测 | `dispatched=false` 误判 FAIL，跑完不退出 | 不依赖 key window，稳定 PASS，跑完自退 |
| 叫回窗口 | `activate(ignoringOtherApps:)` 14+ 被忽略 | `NSApp.activate()` |
| 「建立新账号」后 | — | 不再被误问「已匯入过」（块 C 修好） |

**资料格式没变，`accounts.json` 不用重新登入。** CLI、登入态、除「建立新账号」外的 GUI 路径都不变。

---

## 关联文档

- 用户向：[docs/UPDATE-v0.19.md](UPDATE-v0.19.md)（匯入前提示长什么样、`already=` 怎么看、升级）
- 开发向分版：[docs/CHANGELOG-v0.19.md](CHANGELOG-v0.19.md)（块 A+B 的完整版）、[docs/CHANGELOG-v0.20.md](CHANGELOG-v0.20.md)（块 C）
- 踩坑记录：DEVELOPER 坑 19→22（新增坑 21 `storeID` 非 UUID 硬崩、坑 22 写入前拦截的时机）
- 待办：[docs/ROADMAP.md](ROADMAP.md)（P1 1.1 已完成，下一项 1.2 热键可自订）
