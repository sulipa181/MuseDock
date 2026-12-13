import AppKit
import WebKit
import Carbon.HIToolbox
import ServiceManagement
import Darwin

func isMuseHost(_ host: String?) -> Bool {
    guard let host = host?.lowercased() else { return false }
    return host == "muse.ai" || host.hasSuffix(".muse.ai")
}

func loginIndicatorColor(_ state: String) -> NSColor {
    switch state {
    case "signedIn": return .systemGreen
    case "signedOut": return .systemRed
    default: return .systemOrange
    }
}
func loginIndicatorText(_ state: String, lastKnown: Bool) -> String {
    switch state {
    case "signedIn": return "頁面顯示已登入"
    case "signedOut": return "請登入"
    default: return lastKnown ? "待確認（上次已登入）" : "登入待確認"
    }
}

// MARK: - 帳號資料

struct Account: Codable {
    static let mainGroup = "主力"
    static let backupGroup = "備用"

    var name: String
    var email: String
    var storeID: String
    var group: String
    var slot: Int
    var loggedIn: Bool
    /// 來源 Chrome Profile 目錄（例如 "Profile 11"），空字串表示非 Chrome 匯入
    var profileDir: String
    /// 對話列表指紋 "v1|<筆數>|<hash>"，用來偵測重複登入的同一個 Muse 帳號
    var fingerprint: String
    /// 指紋樣本（左側欄標題），用相似度比對，避免載入不完整造成漏判
    var fpItems: [String]

    enum CodingKeys: String, CodingKey {
        case name, email, storeID, group, slot, loggedIn, profileDir, fingerprint, fpItems
    }

    init(name: String, email: String, storeID: String, group: String = Account.mainGroup,
         slot: Int = 0, loggedIn: Bool = false, profileDir: String = "",
         fingerprint: String = "", fpItems: [String] = []) {
        self.name = name
        self.email = email
        self.storeID = storeID
        self.group = group
        self.slot = slot
        self.loggedIn = loggedIn
        self.profileDir = profileDir
        self.fingerprint = fingerprint
        self.fpItems = fpItems
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        email = try c.decodeIfPresent(String.self, forKey: .email) ?? "未登入"
        storeID = try c.decode(String.self, forKey: .storeID)
        group = try c.decodeIfPresent(String.self, forKey: .group) ?? Account.mainGroup
        slot = try c.decodeIfPresent(Int.self, forKey: .slot) ?? 0
        loggedIn = try c.decodeIfPresent(Bool.self, forKey: .loggedIn) ?? false
        profileDir = try c.decodeIfPresent(String.self, forKey: .profileDir) ?? ""
        fingerprint = try c.decodeIfPresent(String.self, forKey: .fingerprint) ?? ""
        fpItems = try c.decodeIfPresent([String].self, forKey: .fpItems) ?? []
    }

    /// v1 sampled generic sidebar text; ignore it entirely.
    /// v2 contains only hashed, recognized conversation link identifiers.
    var hasUsableFp: Bool {
        fingerprint.hasPrefix("v2|") &&
        Set(fpItems).count >= 5 &&
        fpItems.allSatisfy { $0.count == 64 && $0.allSatisfy { "0123456789abcdef".contains($0) } }
    }

    /// Similarity is evidence only, never a verified account identity.
    func sameAccount(as other: Account) -> Bool {
        guard loggedIn, other.loggedIn, hasUsableFp, other.hasUsableFp else { return false }
        let mine = Set(fpItems), theirs = Set(other.fpItems)
        let common = mine.intersection(theirs).count
        return common >= 5 && Double(common) / Double(max(mine.count, theirs.count)) >= 0.8
    }

}

enum Store {
    static let dir: URL = {
        // MUSE_STATE_DIR 可把狀態檔導到別處：做截圖／示範時用假資料跑，
        // 不碰真實帳號，兩個行程也不會共用同一份 accounts.json（鎖也跟著走）。
        if let custom = ProcessInfo.processInfo.environment["MUSE_STATE_DIR"], !custom.isEmpty {
            let d = URL(fileURLWithPath: custom, isDirectory: true)
            try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
            return d
        }
        let d = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/MuseDock", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: d.path)
        return d
    }()
    static var file: URL { dir.appendingPathComponent("accounts.json") }
    /// 跨行程讀寫鎖，與 accounts.json 同目錄。flock 由 kernel 釋放，不會留下殘留鎖。
    static var lockFile: URL { dir.appendingPathComponent("accounts.lock") }
    /// 上次讀到／寫入的內容指紋，用來發現「檔案被別的行程改過」
    static var lastDigest: String?
    /// 檔案存在卻解不出 `[Account]` 時切成唯讀。一旦為 true，`save` 一律拒絕：
    /// 少一次寫入只是這次改不動，靜默覆蓋卻是所有帳號連 storeID 一起永久消失。
    static var frozen = false
    /// 被隔離的檔名，給 UI／日誌引用
    static var brokenBackup: String?

    static func digest(_ d: Data) -> String {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325          // FNV-1a 64
        for b in d { h = (h ^ UInt64(b)) &* 0x100_0000_01b3 }
        return String(h, radix: 16)
    }

    /// 在 flock 保護下執行。拿不到鎖就直接執行——寧可寫，也不能把 UI 卡住。
    @discardableResult
    static func withLock<T>(_ op: Int32, _ body: () -> T) -> T {
        let fd = open(lockFile.path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { return body() }
        flock(fd, op)
        defer { flock(fd, LOCK_UN); close(fd) }
        return body()
    }

    static func load() -> [Account] {
        // 讀取持共享鎖：避開另一行程 rename 的瞬間
        if FileManager.default.fileExists(atPath: file.path) {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        }
        let data: Data? = withLock(LOCK_SH) {
            let d = try? Data(contentsOf: file)
            lastDigest = d.map(digest)
            return d
        }
        if let data,
           var list = try? JSONDecoder().decode([Account].self, from: data),
           list.allSatisfy({ UUID(uuidString: $0.storeID) != nil }),
           Set(list.map { $0.storeID.lowercased() }).count == list.count,
           Set(list.filter { $0.slot > 0 }.map(\.slot)).count == list.filter({ $0.slot > 0 }).count {
            var next = (list.map(\.slot).max() ?? 0) + 1
            var changed = false
            for i in list.indices where list[i].slot <= 0 {
                list[i].slot = next
                next += 1
                changed = true
            }
            for i in list.indices where !list[i].fingerprint.hasPrefix("v2|") &&
                (!list[i].fingerprint.isEmpty || !list[i].fpItems.isEmpty) {
                list[i].fingerprint = ""
                list[i].fpItems = []
                changed = true
            }
            if changed { save(list) }
            return list
        }
        // ── 到這裡代表「沒有檔案」或「有檔案但解不出結構」，兩者處置必須相反 ──
        //   · 沒有檔案        → 首次啟動，寫入佔位帳號
        //   · 有檔案但解不出  → 可能是未來版本新增的必填欄位、外部改壞、編碼問題。
        //     此時寫入佔位帳號＝把使用者所有帳號連 storeID、指紋一起無聲刪掉。
        //     v0.12 的原子寫只擋得住「半截檔案」，擋不住這一類。
        if let data {
            frozen = true
            brokenBackup = quarantine(data)
            emit("STORE_BROKEN accounts.json 有 \(data.count)B 但解不出結構；已備份為 \(brokenBackup ?? "備份失敗")，本次不寫入")
            // 給 UI 一個能開的畫面；這個結果永遠不會被存回去（save 已被 frozen 擋下）
            return seedAccounts()
        }
        if FileManager.default.fileExists(atPath: file.path) {
            frozen = true
            emit("STORE_BROKEN unreadable account file; refusing writes")
            return seedAccounts()
        }
        // 首次啟動的佔位帳號：讓使用者有卡片可以直接匯入，名字之後可改
        return seedAndPersist()
    }

    /// 只讀，不修補、不建檔。給命令列預檢用：`MUSE_CHROME_LIST` 只是看一眼，
    /// 不該因為跑一次就把 slot 補起來或寫出種子帳號。
    static func peek() -> [Account] {
        guard let data = try? Data(contentsOf: file),
              let list = try? JSONDecoder().decode([Account].self, from: data) else { return [] }
        return list
    }

    /// 解不出結構時把原檔另存一份，只保留最近 5 份（同一台機器反覆出錯不會塞滿目錄）。
    static func quarantine(_ data: Data) -> String? {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyyMMdd-HHmmss"
        let name = "accounts.broken-\(fmt.string(from: Date())).json"
        let url = dir.appendingPathComponent(name)
        do {
            try data.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            emit("STORE_BROKEN_ERR 備份失敗 \(error.localizedDescription)")
            return nil
        }
        let fm = FileManager.default
        if let names = try? fm.contentsOfDirectory(atPath: dir.path) {
            let olds = names.filter { $0.hasPrefix("accounts.broken-") && $0 != name }.sorted()
            for old in olds.dropLast(4) { try? fm.removeItem(at: dir.appendingPathComponent(old)) }
        }
        return name
    }

    static func seedAccounts() -> [Account] {
        [
            Account(name: "帳號 1", email: "未登入", storeID: UUID().uuidString, group: Account.mainGroup, slot: 1),
            Account(name: "帳號 2", email: "未登入", storeID: UUID().uuidString, group: Account.backupGroup, slot: 2),
        ]
    }

    static func seedAndPersist() -> [Account] {
        let seed = seedAccounts()
        save(seed)
        return seed
    }

    static func save(_ list: [Account]) {
        if frozen {
            // 每次都印：這行若在一小時內出現幾十次，代表某段程式碼一直「以為自己在修資料」，
            // 實際全被擋掉了——從日誌就能看出是哪裡。
            emit("STORE_FROZEN 拒絕寫入（accounts.json 已備份為 \(brokenBackup ?? "?" )）；請處理後重啟")
            return
        }
        guard let data = try? JSONEncoder().encode(list) else {
            emit("STORE_SAVE_ERR encode failed count=\(list.count)")
            return
        }
        let fd = open(lockFile.path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { emit("STORE_SAVE_ERR lock open"); return }
        guard flock(fd, LOCK_EX) == 0 else { close(fd); emit("STORE_SAVE_ERR lock acquire"); return }
        defer { flock(fd, LOCK_UN); close(fd) }
        let existing = try? Data(contentsOf: file)
        if let existing, digest(existing) != lastDigest {
            frozen = true
            emit("STORE_CONFLICT external change; refusing overwrite")
            return
        }
        if existing == nil && (lastDigest != nil || FileManager.default.fileExists(atPath: file.path)) {
            frozen = true
            emit("STORE_CONFLICT missing or unreadable account file; refusing overwrite")
            return
        }
        do {
            try data.write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            lastDigest = digest(data)
        } catch {
            emit("STORE_SAVE_ERR \(error.localizedDescription)")
        }
    }

    // MARK: 網站資料目錄

    /// WebKit 依 storeID 建立的資料目錄。
    /// `WKWebsiteDataStore.removeData(...)` 只清 cookie/localStorage/IndexedDB 那幾類，
    /// NetworkCache、AlternativeServices、MediaKeys 會留在這個目錄裡，所以刪帳號要另外補刀。
    static func websiteDataDir(for storeID: String) -> URL? {
        // 只接受合法 UUID，避免拼出奇怪的相對路徑
        guard UUID(uuidString: storeID) != nil else { return nil }
        let bundleID = Bundle.main.bundleIdentifier ?? "local.sulipa.musedock"
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/WebKit", isDirectory: true)
            .appendingPathComponent(bundleID, isDirectory: true)
            .appendingPathComponent("WebsiteDataStore", isDirectory: true)
            .appendingPathComponent(storeID, isDirectory: true)
    }

    /// 目錄大小（給日誌與自測用），不存在回 nil
    static func websiteDataSize(for storeID: String) -> String? {
        guard let dir = websiteDataDir(for: storeID),
              FileManager.default.fileExists(atPath: dir.path) else { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/du")
        p.arguments = ["-sh", dir.path]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        p.waitUntilExit()
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return out.split(separator: "\t").first.map(String.init)?.trimmingCharacters(in: .whitespaces)
    }

    /// 刪掉 storeID 對應的整個 WebKit 資料目錄。
    /// WebKit 可能還握著檔案句柄，刪不掉時重試幾次；完成後在 main queue 回呼。
    static func purgeWebsiteDataDir(for storeID: String,
                                    completion: ((_ removed: Bool, _ detail: String) -> Void)? = nil) {
        guard let dir = websiteDataDir(for: storeID) else {
            DispatchQueue.main.async { completion?(false, "invalid storeID") }
            return
        }
        let fm = FileManager.default
        DispatchQueue.global(qos: .utility).async {
            let before = websiteDataSize(for: storeID) ?? "0"
            var removed = false
            for attempt in 1...4 {
                guard fm.fileExists(atPath: dir.path) else { removed = true; break }
                try? fm.removeItem(at: dir)
                if !fm.fileExists(atPath: dir.path) { removed = true; break }
                if attempt < 4 { Thread.sleep(forTimeInterval: 0.4) }
            }
            let detail = removed ? "removed \(before)" : "still present \(websiteDataSize(for: storeID) ?? "?")"
            DispatchQueue.main.async { completion?(removed, detail) }
        }
    }
}

// MARK: - 頭像快取

/// Muse 沒有「使用者頭像」，但每個帳號的 AI 夥伴形象（`<video>` 動畫）不同，
/// 抽一幀存成 PNG 當卡片頭像。檔案跟著 storeID 走，換裝置／清資料就重抓。
enum AvatarStore {
    /// 放在 Store.dir 底下，所以 `MUSE_STATE_DIR` 一換，快取也跟著隔離
    static var dir: URL {
        let d = Store.dir.appendingPathComponent("avatars", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    static func file(for storeID: String) -> URL {
        dir.appendingPathComponent("\(storeID).png")
    }

    static func image(for storeID: String) -> NSImage? {
        guard !storeID.isEmpty else { return nil }
        let f = file(for: storeID)
        guard FileManager.default.fileExists(atPath: f.path) else { return nil }
        return NSImage(contentsOf: f)
    }

    static func save(png: Data, for storeID: String) -> Bool {
        guard !storeID.isEmpty, NSImage(data: png) != nil else { return false }
        do {
            try png.write(to: file(for: storeID), options: .atomic)
            return true
        } catch {
            emit("AVATAR_SAVE_ERR \(error.localizedDescription)")
            return false
        }
    }

    static func remove(for storeID: String) {
        guard !storeID.isEmpty else { return }
        try? FileManager.default.removeItem(at: file(for: storeID))
    }

    /// `data:image/png;base64,...` → Data
    static func decodeDataURL(_ s: String) -> Data? {
        guard s.hasPrefix("data:image/"), let comma = s.firstIndex(of: ",") else { return nil }
        return Data(base64Encoded: String(s[s.index(after: comma)...]))
    }

    /// 診斷用：快取目錄內有幾張圖
    static func count() -> Int {
        (try? FileManager.default.contentsOfDirectory(atPath: dir.path))?.filter { $0.hasSuffix(".png") }.count ?? 0
    }
}

// MARK: - 小工具

final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

// MARK: - 主題色（跟隨系統深／淺色）

enum Theme {
    static func dynamic(_ light: NSColor, _ dark: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
        }
    }
    static let sidebar = dynamic(
        NSColor(srgbRed: 0.960, green: 0.960, blue: 0.968, alpha: 1),
        NSColor(srgbRed: 0.121, green: 0.121, blue: 0.133, alpha: 1))
    static let content = dynamic(
        NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 1),
        NSColor(srgbRed: 0.086, green: 0.086, blue: 0.094, alpha: 1))
    static let accent = dynamic(
        NSColor(srgbRed: 0.239, green: 0.510, blue: 0.933, alpha: 1),
        NSColor(srgbRed: 0.345, green: 0.596, blue: 0.984, alpha: 1))
    static let hairline = dynamic(
        NSColor(white: 0, alpha: 0.09),
        NSColor(white: 1, alpha: 0.09))
}

final class SidebarView: NSView {
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        wantsLayer = true
        layer?.backgroundColor = Theme.sidebar.cgColor
    }
}

final class CanvasView: NSView {
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        wantsLayer = true
        layer?.backgroundColor = Theme.content.cgColor
    }
}

enum Palette {
    static let colors: [NSColor] = [
        NSColor(srgbRed: 0.29, green: 0.56, blue: 0.95, alpha: 1),
        NSColor(srgbRed: 0.95, green: 0.45, blue: 0.35, alpha: 1),
        NSColor(srgbRed: 0.36, green: 0.72, blue: 0.48, alpha: 1),
        NSColor(srgbRed: 0.62, green: 0.45, blue: 0.90, alpha: 1),
        NSColor(srgbRed: 0.95, green: 0.66, blue: 0.28, alpha: 1),
        NSColor(srgbRed: 0.25, green: 0.72, blue: 0.78, alpha: 1),
    ]
    static func color(for name: String) -> NSColor {
        var h: UInt32 = 5381
        for b in name.utf8 { h = (h &* 33) &+ UInt32(b) }
        return colors[Int(h % UInt32(colors.count))]
    }
}

final class AvatarView: NSView {
    private let tint: NSColor
    private let initial: String
    private let portrait: NSImage?

    init(name: String, diameter: CGFloat, image: NSImage? = nil) {
        tint = Palette.color(for: name)
        let first = name.trimmingCharacters(in: .whitespaces).first.map { String($0) } ?? "M"
        initial = first.uppercased()
        portrait = image
        super.init(frame: NSRect(x: 0, y: 0, width: diameter, height: diameter))
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: diameter).isActive = true
        heightAnchor.constraint(equalToConstant: diameter).isActive = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        let d = min(bounds.width, bounds.height)
        let rect = NSRect(x: (bounds.width - d) / 2, y: (bounds.height - d) / 2, width: d, height: d)
        let circle = NSBezierPath(ovalIn: rect)

        if let portrait {
            // 有抓到的形象就圓形裁切畫上去；底色墊一層，避免 PNG 半透明處透出桌面
            NSGraphicsContext.saveGraphicsState()
            circle.addClip()
            tint.withAlphaComponent(0.18).setFill()
            rect.fill()
            portrait.draw(in: rect, from: NSRect(origin: .zero, size: portrait.size),
                          operation: .sourceOver, fraction: 1, respectFlipped: false, hints: nil)
            NSGraphicsContext.restoreGraphicsState()
            // 內圈細線：深色頭像貼在淺色側欄時比較有邊界感
            NSColor.labelColor.withAlphaComponent(0.12).setStroke()
            let ring = NSBezierPath(ovalIn: rect.insetBy(dx: 0.5, dy: 0.5))
            ring.lineWidth = 1
            ring.stroke()
            return
        }

        tint.setFill()
        circle.fill()
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: d * 0.44, weight: .semibold),
            .foregroundColor: NSColor.white,
        ]
        let str = NSAttributedString(string: initial, attributes: attrs)
        let size = str.size()
        str.draw(at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2))
    }
}

final class BadgeView: NSView {
    var text: String { didSet { widthC.constant = BadgeView.width(for: text, fontSize: fontSize); needsDisplay = true } }
    private let fontSize: CGFloat
    private var widthC: NSLayoutConstraint!

    init(_ text: String, fontSize: CGFloat = 9.5) {
        self.text = text
        self.fontSize = fontSize
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        widthC = widthAnchor.constraint(equalToConstant: BadgeView.width(for: text, fontSize: fontSize))
        widthC.isActive = true
        heightAnchor.constraint(equalToConstant: 15).isActive = true
    }

    required init?(coder: NSCoder) { fatalError() }

    static func width(for text: String, fontSize: CGFloat) -> CGFloat {
        let w = (text as NSString).size(withAttributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .semibold),
        ]).width
        return max(19, w + 9)
    }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.secondaryLabelColor.withAlphaComponent(0.13).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 4, yRadius: 4).fill()
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .semibold),
            .foregroundColor: NSColor.secondaryLabelColor,
        ]
        let s = NSAttributedString(string: text, attributes: attrs)
        let size = s.size()
        s.draw(at: NSPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2))
    }
}


// MARK: - 藍色實心按鈕

final class AccentButton: NSButton {
    private let titleInset: CGFloat

    init(_ title: String, symbol: String? = nil, fontSize: CGFloat = 11.5,
         height: CGFloat = 22, target: AnyObject?, action: Selector) {
        titleInset = symbol == nil ? 14 : 8
        super.init(frame: .zero)
        self.title = title
        self.target = target
        self.action = action
        isBordered = false
        bezelStyle = .regularSquare
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.backgroundColor = Theme.accent.cgColor
        font = .systemFont(ofSize: fontSize, weight: .semibold)
        if let symbol, let img = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) {
            image = img
            imagePosition = .imageLeading
        }
        contentTintColor = .white
        attributedTitle = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: fontSize, weight: .semibold),
            .foregroundColor: NSColor.white,
        ])
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: height).isActive = true
        var w = (title as NSString).size(withAttributes: [
            .font: NSFont.systemFont(ofSize: fontSize, weight: .semibold)]).width + titleInset * 2
        if symbol != nil { w += 16 }
        widthAnchor.constraint(equalToConstant: ceil(w)).isActive = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override func updateLayer() {
        layer?.backgroundColor = Theme.accent.cgColor
        layer?.cornerRadius = 6
    }
}


// MARK: - 分組標題

final class SectionHeader: NSView {
    init(_ text: String) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 26).isActive = true
        let label = NSTextField(labelWithAttributedString: NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 10.5, weight: .semibold),
            .foregroundColor: NSColor.tertiaryLabelColor,
            .kern: 0.6,
        ]))
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }
}

// MARK: - 帳號卡片

final class AccountCard: NSView {
    var onClick: (() -> Void)?
    var isSelected = false { didSet { updateAppearance() } }
    private var hover = false { didSet { updateAppearance() } }
    private var tracking: NSTrackingArea?

    init(account: Account, index: Int, shortcutModifier: String, duplicateOf: (slot: Int, name: String)? = nil, loginState: String = "unknown") {
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 64).isActive = true

        let avatar = AvatarView(name: account.name, diameter: 32,
                                image: AvatarStore.image(for: account.storeID))
        let name = NSTextField(labelWithString: account.name)
        name.font = .systemFont(ofSize: 14, weight: .semibold)
        name.textColor = .labelColor
        name.lineBreakMode = .byTruncatingTail
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let badge = BadgeView("\(shortcutModifier)\(index + 1)")

        let dot = NSView()
        dot.wantsLayer = true
        dot.layer?.backgroundColor = loginIndicatorColor(loginState)
            .withAlphaComponent(0.9).cgColor
        dot.layer?.cornerRadius = 2.5
        dot.translatesAutoresizingMaskIntoConstraints = false
        dot.widthAnchor.constraint(equalToConstant: 5).isActive = true
        dot.heightAnchor.constraint(equalToConstant: 5).isActive = true

        // 副標題：標明來源（Chrome Profile）＋該 Profile 的 Google 帳號
        let hasEmail = account.email.contains("@")
        let hasProfile = !account.profileDir.isEmpty
        let statusText = loginIndicatorText(loginState, lastKnown: account.loggedIn)
        let subText = hasProfile ? "\(account.profileDir) · \(statusText)" : statusText
        let sub = NSTextField(labelWithString: subText)
        sub.font = .systemFont(ofSize: 11)
        sub.textColor = .secondaryLabelColor
        sub.lineBreakMode = .byTruncatingMiddle
        sub.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        var views: [NSView] = [avatar, name, badge, dot, sub]
        // 重複登入同一個 Muse 帳號時，在右上角標一個警示
        var warn: NSTextField?
        if let dup = duplicateOf {
            let w = NSTextField(labelWithString: "⚠︎")
            w.font = .systemFont(ofSize: 11, weight: .semibold)
            w.textColor = NSColor.systemOrange
            w.setContentHuggingPriority(.required, for: .horizontal)
            w.toolTip = "與 \(dup.slot) 號的對話連結高度相似，疑似重複；請自行確認帳號身分"
            self.toolTip = "\(account.name)：疑似與 \(dup.slot) 號（\(dup.name)）重複，非身分驗證"
            warn = w
            views.append(w)
        } else if hasProfile {
            self.toolTip = "\(account.name)：來自 Chrome \(account.profileDir)\(hasEmail ? "（\(account.email)）" : "")"
        }

        for v in views {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }

        NSLayoutConstraint.activate([
            avatar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 11),
            avatar.centerYAnchor.constraint(equalTo: centerYAnchor),

            name.leadingAnchor.constraint(equalTo: avatar.trailingAnchor, constant: 10),
            name.topAnchor.constraint(equalTo: topAnchor, constant: 14),

            badge.leadingAnchor.constraint(equalTo: name.trailingAnchor, constant: 6),
            badge.centerYAnchor.constraint(equalTo: name.centerYAnchor),
            badge.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -11),

            dot.leadingAnchor.constraint(equalTo: name.leadingAnchor),
            dot.centerYAnchor.constraint(equalTo: sub.centerYAnchor),

            sub.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 5),
            sub.topAnchor.constraint(equalTo: name.bottomAnchor, constant: 3),
            sub.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -11),
        ])

        if let warn {
            NSLayoutConstraint.activate([
                warn.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -11),
                warn.centerYAnchor.constraint(equalTo: name.centerYAnchor),
                badge.trailingAnchor.constraint(lessThanOrEqualTo: warn.leadingAnchor, constant: -6),
            ])
        }

        let click = NSClickGestureRecognizer(target: self, action: #selector(handleClick))
        addGestureRecognizer(click)
        updateAppearance()
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func handleClick() { onClick?() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = tracking { removeTrackingArea(t) }
        let t = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                               owner: self, userInfo: nil)
        addTrackingArea(t)
        tracking = t
    }

    override func mouseEntered(with event: NSEvent) { hover = true }
    override func mouseExited(with event: NSEvent) { hover = false }

    private func updateAppearance() {
        guard let layer else { return }
        layer.cornerRadius = 10
        layer.borderWidth = isSelected ? 1 : 0
        layer.borderColor = Theme.accent.withAlphaComponent(0.75).cgColor
        if isSelected {
            layer.backgroundColor = Theme.accent.withAlphaComponent(0.13).cgColor
        } else if hover {
            layer.backgroundColor = NSColor.labelColor.withAlphaComponent(0.07).cgColor
        } else {
            layer.backgroundColor = NSColor.clear.cgColor
        }
    }
}

// MARK: - 帳號切換快捷鍵（⌘1–⌘9，僅 MuseDock 前台生效）

// 為什麼用 Carbon 全域熱鍵，而不是選單 keyEquivalent 或本地監視器：
// macOS 14 的「協作式激活」讓背景啟動的 App 無法可靠地 `activate` 成為前台，
// 於是「選單 keyEquivalent／本地監視器」這種「只在 App 是 key app 時才收得到
// 按鍵」的機制會失效——App 收不到按鍵，熱鍵完全沒反應。
//
// Carbon `RegisterEventHotKey` 是全域熱鍵，任何 App 前台都收得到 ⌘1–⌘9；我們在
// 回呼裡檢查 `NSApp.isActive`，只有 MuseDock 是前台時才切帳號，否則放行（不響應）。
// 為了不搶走別人的 ⌘1–⌘9（例如 Chrome 用它切分頁），只在 MuseDock active 時註冊、
// resign 時註銷——這正好就是「Chrome 式：僅前台生效」的語意。
final class GlobalHotKeys {
    /// ⌘1–⌘9 對應的 Carbon 熱鍵引用（key = slot 1–9）
    private var refs: [Int: EventHotKeyRef] = [:]
    /// 按下 ⌘n 時回呼 n（1–9）
    var onPress: ((Int) -> Void)?

    private var handler: EventHandlerRef?

    func register(slots: [Int]) {
        unregister()
        guard !slots.isEmpty, onPress != nil else { return }

        // 安裝事件處理器：收到我們註冊的熱鍵就回呼 onPress
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                      eventKind: UInt32(kEventHotKeyPressed))
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(GetApplicationEventTarget(), { _, event, userData in
            guard let userData else { return noErr }
            let hk = Unmanaged<GlobalHotKeys>.fromOpaque(userData).takeUnretainedValue()
            var hotKeyID = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject),
                              EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID)
            hk.onPress?(Int(hotKeyID.id))
            return noErr
        }, 1, &eventType, selfPtr, &handler)

        let keys = [kVK_ANSI_1,kVK_ANSI_2,kVK_ANSI_3,kVK_ANSI_4,kVK_ANSI_5,kVK_ANSI_6,kVK_ANSI_7,kVK_ANSI_8,kVK_ANSI_9]
        for n in Set(slots).filter({ (1...9).contains($0) }) {
            var hotKeyID = EventHotKeyID(signature: OSType(0x4D555344), id: UInt32(n)) // "MUSD"
            var ref: EventHotKeyRef?
            let status = RegisterEventHotKey(
                UInt32(keys[n - 1]),
                UInt32(cmdKey),
                hotKeyID,
                GetApplicationEventTarget(),
                0,
                &ref)
            if status == noErr, let ref { refs[n] = ref }
        }
    }

    func unregister() {
        for (_, ref) in refs { UnregisterEventHotKey(ref) }
        refs.removeAll()
        if let handler { RemoveEventHandler(handler); self.handler = nil }
    }
}

// MARK: - 主控

final class Controller: NSObject, WKNavigationDelegate, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    let window: NSWindow
    var accounts: [Account]
    var webViews: [String: WKWebView] = [:]
    var chromeProfiles: [ChromeProfile] = []
    var statusItem: NSStatusItem?
    /// 第二實例發來的「叫回視窗」通知（持有 token，否則會被釋放）
    var showObserver: NSObjectProtocol?
    /// 指紋計算中的 storeID，避免重入
    var fpBusy: Set<String> = []
    /// 各 storeID 上次計算指紋的時間
    var fpAt: [String: Date] = [:]
    /// 登入探測中的 storeID，避免重入
    var loginProbeBusy: Set<String> = []
    /// 各 storeID 上次登入探測的時間（節流用）
    var loginProbeAt: [String: Date] = [:]
    /// 登入探測節流秒數
    let loginProbeInterval: TimeInterval = 180
    /// 閒置多久釋放非當前帳號的 WebView（秒）。10 分鐘＝「切回去不痛」與「省記憶體」的折中。
    var idleReleaseAfter: TimeInterval {
        if let raw = ProcessInfo.processInfo.environment["MUSE_IDLE_RELEASE_SEC"],
           let seconds = Double(raw), seconds.isFinite, seconds >= 0 { return seconds }
        let saved = UserDefaults.standard.object(forKey: "idleReleaseSeconds") as? Int ?? 180
        return [0, 60, 180, 300, 600, -1].contains(saved) ? (saved < 0 ? .infinity : Double(saved)) : 180
    }
    var hiddenSince: Date?
    var releaseChecks: [String: UUID] = [:]
    var recoveryAt: [String: Date] = [:]
    var loginStates: [String: String] = [:]
    var loginRefreshTimer: Timer?
    var fpTokens: [String: UUID] = [:]
    var loginTokens: [String: UUID] = [:]
    /// 各 storeID 最後一次被選取的時間
    var lastActiveAt: [String: Date] = [:]
    /// 掃描閒置帳號的計時器
    var idleTimer: Timer?
    /// 最近一次探測結果（storeID → 是否登入），自測用
    var lastProbe: [String: Bool] = [:]
    /// 頭像抓取中的 storeID，避免重入（抽幀要等影片解碼，比一般操作慢）
    var avatarBusy: Set<String> = []
    /// 各 storeID 上次「嘗試」抓頭像的時間：失敗也記，否則每次 didFinish 都會重試
    var avatarAt: [String: Date] = [:]
    var cards: [AccountCard] = []
    /// 每個帳號還沒執行的「補焦點」工作，用來去重
    var focusWork: [String: DispatchWorkItem] = [:]
    var current: Int = 0

    let contentHost = CanvasView()
    var sidebarView: SidebarView!
    var rootView: CanvasView!
    let cardStack = NSStackView()
    let statusLabel = NSTextField(labelWithString: "⌘1–9 切換帳號")
    let countBadge = BadgeView("0", fontSize: 10)
    let globalHotKeys = GlobalHotKeys()
    let url = URL(string: "https://muse.ai")!

    override init() {
        accounts = Store.load()

        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1240, height: 840),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        window.title = "MuseDock"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.minSize = NSSize(width: 900, height: 600)
        window.center()
        window.setFrameAutosaveName("MuseDockMain")
        window.isReleasedWhenClosed = false   // 常駐：關窗後仍保留，可從選單列叫回
        window.appearance = nil // 跟隨系統深／淺色

        // 截圖輔助：縮進「可見區域」（避開選單列與 Dock），並印出 frame 供裁圖換算。
        // 只在設了 MUSE_WINDOW_FIT=1 時生效，平常不改變使用者調好的視窗大小。
        if ProcessInfo.processInfo.environment["MUSE_WINDOW_FIT"] == "1", let screen = NSScreen.main {
            let vf = screen.visibleFrame
            var f = window.frame
            // 固定成設計尺寸 1240×840（太小的螢幕才縮），這樣每版截圖比例一致
            f.size = NSSize(width: min(1240, vf.width - 16), height: min(840, vf.height - 16))
            f.origin = NSPoint(x: vf.minX + (vf.width - f.width) / 2,
                               y: vf.minY + (vf.height - f.height) / 2)
            window.setFrame(f, display: true)
            emit("WINDOW_FRAME x=\(Int(f.minX)) y=\(Int(f.minY)) w=\(Int(f.width)) h=\(Int(f.height))"
                  + " screen=\(Int(screen.frame.width))x\(Int(screen.frame.height)) scale=\(Int(screen.backingScaleFactor))")
        }

        super.init()
        window.delegate = self

        let root = CanvasView()
        root.translatesAutoresizingMaskIntoConstraints = false
        rootView = root

        // ── 側邊欄 ──
        let sidebar = SidebarView()
        sidebar.translatesAutoresizingMaskIntoConstraints = false
        sidebarView = sidebar

        let header = NSView()
        header.translatesAutoresizingMaskIntoConstraints = false
        sidebar.addSubview(header)

        let title = NSTextField(labelWithString: "Muse · Meta")
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        title.textColor = .labelColor
        title.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(title)

        countBadge.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(countBadge)

        let addBtn = AccentButton("新增", symbol: "plus", target: self, action: #selector(addAccount))
        header.addSubview(addBtn)

        let moreBtn = NSButton(image: NSImage(systemSymbolName: "ellipsis", accessibilityDescription: "更多")!,
                               target: self, action: #selector(showMoreMenu(_:)))
        moreBtn.isBordered = false
        moreBtn.contentTintColor = .secondaryLabelColor
        moreBtn.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(moreBtn)

        // ── 卡片清單 ──
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.autohidesScrollers = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        sidebar.addSubview(scroll)

        let doc = FlippedView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = doc

        cardStack.orientation = .vertical
        cardStack.spacing = 4
        cardStack.alignment = .width
        cardStack.edgeInsets = NSEdgeInsets(top: 4, left: 8, bottom: 8, right: 8)
        cardStack.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(cardStack)

        // ── 底部狀態 ──
        statusLabel.font = .systemFont(ofSize: 10.5)
        statusLabel.textColor = .tertiaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        sidebar.addSubview(statusLabel)

        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: sidebar.topAnchor, constant: 34),
            header.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            header.heightAnchor.constraint(equalToConstant: 34),

            title.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 16),
            title.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            countBadge.leadingAnchor.constraint(equalTo: title.trailingAnchor, constant: 7),
            countBadge.centerYAnchor.constraint(equalTo: title.centerYAnchor),

            addBtn.trailingAnchor.constraint(equalTo: moreBtn.leadingAnchor, constant: -4),
            addBtn.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            moreBtn.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -10),
            moreBtn.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            moreBtn.widthAnchor.constraint(equalToConstant: 22),

            scroll.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 2),
            scroll.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: statusLabel.topAnchor, constant: -6),

            doc.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            doc.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
            doc.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),

            cardStack.topAnchor.constraint(equalTo: doc.topAnchor),
            cardStack.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
            cardStack.trailingAnchor.constraint(equalTo: doc.trailingAnchor),
            cardStack.bottomAnchor.constraint(equalTo: doc.bottomAnchor),

            statusLabel.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 16),
            statusLabel.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -12),
            statusLabel.bottomAnchor.constraint(equalTo: sidebar.bottomAnchor, constant: -10),
        ])

        // ── 右側內容 ──
        contentHost.translatesAutoresizingMaskIntoConstraints = false

        let divider = NSView()
        divider.wantsLayer = true
        divider.layer?.backgroundColor = Theme.hairline.cgColor
        divider.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(sidebar)
        root.addSubview(divider)
        root.addSubview(contentHost)
        window.contentView = root

        NSLayoutConstraint.activate([
            sidebar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            sidebar.topAnchor.constraint(equalTo: root.topAnchor),
            sidebar.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            sidebar.widthAnchor.constraint(equalToConstant: 280),

            divider.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            divider.topAnchor.constraint(equalTo: root.topAnchor),
            divider.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            divider.widthAnchor.constraint(equalToConstant: 1),

            contentHost.leadingAnchor.constraint(equalTo: divider.trailingAnchor),
            contentHost.topAnchor.constraint(equalTo: root.topAnchor),
            contentHost.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            contentHost.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])

        // Do not scan browser profile data on startup; normal web login is preferred.
        rebuildCards()
        buildMenu()
        setupStatusItem()
        reportDuplicates()

        // 有人重複啟動時，第二個行程會發這個通知，這裡負責把視窗叫回來
        showObserver = DistributedNotificationCenter.default().addObserver(
            forName: InstanceLock.showNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.showWindow()
        }

        window.contentView?.layoutSubtreeIfNeeded()

        if SNAPSHOT {
            window.orderBack(nil)
            if accounts.isEmpty { showEmptyState() } else { cards.first?.isSelected = true }
            window.contentView?.layoutSubtreeIfNeeded()
            return
        }
        if PROBE_MODE {
            if ProcessInfo.processInfo.environment["MUSE_SHOW"] == "1" {
                window.orderFrontRegardless()   // 需要可見視窗才能測 rAF／hydration
            }
            return
        }


        if RESOURCE_SELFTEST { window.orderBack(nil) }
        else { window.makeKeyAndOrderFront(nil); activateAppRetry() }
        if !RESOURCE_SELFTEST { startIdleTimer(); startLoginRefreshTimer() }
        if accounts.isEmpty {
            showEmptyState()
        } else {
            let start = Int(ProcessInfo.processInfo.environment["MUSE_START_SLOT"] ?? "")
                .flatMap { slot in accounts.firstIndex(where: { $0.slot == slot }) } ?? 0
            select(start)
            warnIfStoreFrozen()
            if KEYTEST, let other = accounts.indices.first(where: { $0 != start }) {
                // 自檢：3 秒後自動切到另一個帳號，看第一響應者有沒有跟著換過去
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                    self?.select(other)
                }
                pasteSelfTest(delay: 9)   // 等頁面載完才有 body 可以塞測試輸入框
            }
            if HOTKEY_TEST {
                // 自檢：等頁面載一下，再走一次「選單 ⌘n → switchTo → probeFocus 決策」鏈路
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                    self?.hotKeySelfTest { exit(0) }
                }
            }
        }
    }

    // MARK: 卡片

    /// 畫面順序：主力全部在前、備用全部在後，各自維持原陣列順序
    var visualOrder: [Int] {
        let main = accounts.indices.filter { accounts[$0].group == Account.mainGroup }
        let back = accounts.indices.filter { accounts[$0].group != Account.mainGroup }
        return main + back
    }

    // MARK: 帳號指紋（偵測重複登入）

    // Do not use titles, avatars or general navigation labels as identity evidence.
    // Unrecognized route formats intentionally yield no evidence.
    private let fingerprintJS = """
    if (document.visibilityState !== 'visible' || !globalThis.crypto?.subtle) return JSON.stringify([]);
    const ids = new Set();
    for (const e of document.querySelectorAll('a[href]')) {
      const r = e.getBoundingClientRect(), st = getComputedStyle(e);
      if (r.width < 1 || r.height < 1 || r.left < 0 || r.left > 400 || st.display === 'none' || st.visibility === 'hidden') continue;
      try {
        const u = new URL(e.href, location.href);
        if (u.origin !== location.origin) continue;
        const m = u.pathname.match(/^\\/(?:chat|chats|conversation|conversations|thread|threads|c)\\/([A-Za-z0-9_-]{16,128})\\/?$/);
        if (!m || !/[0-9]/.test(m[1])) continue;
        ids.add(m[1]);
      } catch (_) {}
    }
    const picked = [...ids].sort().slice(0, 64);
    const enc = new TextEncoder();
    const digests = await Promise.all(picked.map(async id => {
      const b = await crypto.subtle.digest('SHA-256', enc.encode('MuseDock-v2:' + id));
      return [...new Uint8Array(b)].map(x=>x.toString(16).padStart(2,'0')).join('');
    }));
    return JSON.stringify(digests.sort());
    """

    func scheduleFingeremit(for index: Int, attempt: Int = 0) {
        guard !DEMO, accounts.indices.contains(index), index == current, window.isVisible else { return }
        let acc = accounts[index], id = acc.storeID
        guard loginStates[id] == "signedIn", let w = webViews[id], isMuseHost(w.url?.host),
              fpTokens[id] == nil else { return }
        if let t = fpAt[id], Date().timeIntervalSince(t) < 180 { return }
        let token = UUID()
        fpTokens[id] = token
        fpBusy.insert(id)
        fpAt[id] = Date()
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
            guard let self, self.fpTokens[id] == token else { return }
            self.fpTokens.removeValue(forKey: id)
            self.fpBusy.remove(id)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self, weak w] in
            guard let self, self.fpTokens[id] == token else { return }
            guard let w, self.webViews[id] === w, self.accounts.indices.contains(self.current),
                  self.accounts[self.current].storeID == id, self.loginStates[id] == "signedIn",
                  self.window.isVisible, isMuseHost(w.url?.host) else {
                self.fpTokens.removeValue(forKey: id); self.fpBusy.remove(id); return
            }
            w.callAsyncJavaScript(self.fingerprintJS, arguments: [:], in: nil, in: .page) { [weak self, weak w] result in
                guard let self, self.fpTokens[id] == token else { return }
                self.fpTokens.removeValue(forKey: id); self.fpBusy.remove(id)
                guard let w, self.webViews[id] === w, self.loginStates[id] == "signedIn",
                      let idx = self.accounts.firstIndex(where: { $0.storeID == id }), idx == self.current,
                      self.window.isVisible,
                      case .success(let value) = result, let text = value as? String,
                      let data = text.data(using: .utf8),
                      let decoded = try? JSONDecoder().decode([String].self, from: data) else { return }
                let samples = Array(Set(decoded.filter { $0.count == 64 && $0.allSatisfy { "0123456789abcdef".contains($0) } })).sorted()
                emit("FP count=\(samples.count)")
                // A sparse, changed or unrecognized UI must never produce a duplicate warning.
                let accepted = samples.count >= 5 ? samples : []
                let fp = accepted.isEmpty ? "" : "v2|\(accepted.count)"
                if self.accounts[idx].fingerprint != fp || self.accounts[idx].fpItems != accepted {
                    self.accounts[idx].fingerprint = fp
                    self.accounts[idx].fpItems = accepted
                    Store.save(self.accounts)
                    self.rebuildCards()
                    self.reportDuplicates()
                }
            }
        }
    }

    /// 有重複時更新狀態列與選單，並印出診斷
    func reportDuplicates() {
        let dups = duplicateMap()
        buildMenu()
        guard !dups.isEmpty else { return }
        let text = dups.sorted { accounts[$0.key].slot < accounts[$1.key].slot }
            .map { "\(accounts[$0.key].slot) 號（\(accounts[$0.key].name)）與 \(accounts[$0.value].slot) 號疑似重複" }
            .joined(separator: "、")
        statusLabel.stringValue = "⚠︎ 疑似重複帳號：" + text
        emit("DUP suspected count=\(dups.count)")
    }

    // MARK: 登入狀態即時化

    private let loginProbeJS = """
    const visible = e => {
      const r = e.getBoundingClientRect(), st = getComputedStyle(e);
      return r.width > 0 && r.height > 0 && st.display !== 'none' && st.visibility !== 'hidden';
    };
    if (document.readyState !== 'complete' || document.visibilityState !== 'visible') return 'unknown';
    const nodes = [...document.querySelectorAll('button,a,[role="button"]')].filter(visible);
    const label = e => (e.getAttribute('aria-label') || e.innerText || '').trim();
    const login = nodes.some(e => /^(登入|登錄|註冊|注册|sign in|log in|sign up|create account|continue with (google|facebook|apple))$/i.test(label(e)));
    const password = [...document.querySelectorAll('input[type="password"]')].some(visible);
    const composer = [...document.querySelectorAll('textarea,[contenteditable="true"],[role="textbox"]')].some(visible);
    const send = nodes.some(e => /傳送訊息|發送訊息|Send (a )?message|New chat|New conversation|新對話|新聊天/i.test(label(e)));
    const authPath = /^\\/(login|signin|sign-in|signup|sign-up|auth)(\\/|$)/i.test(location.pathname);
    if (composer && send) return (login || password || authPath) ? 'unknown' : 'signedIn';
    if (password || (authPath && login)) return 'signedOut';
    if (composer) return 'unknown';
    if (login) return 'signedOut';
    return 'unknown';
    """

    func cancelLoginProbe(_ id: String) {
        loginTokens.removeValue(forKey: id)
        loginProbeBusy.remove(id)
        loginProbeAt.removeValue(forKey: id)
    }

    func scheduleLoginProbe(for index: Int, force: Bool = false, attempt: Int = 0) {
        guard !DEMO, accounts.indices.contains(index), index == current, window.isVisible,
              !window.isMiniaturized else { return }
        let id = accounts[index].storeID
        guard let w = webViews[id], isMuseHost(w.url?.host), loginTokens[id] == nil else { return }
        if !force, let t = loginProbeAt[id], Date().timeIntervalSince(t) < loginProbeInterval { return }
        loginProbeBusy.insert(id)
        loginProbeAt[id] = Date()
        let token = UUID()
        loginTokens[id] = token
        let delays: [Double] = [3, 5, 10, 15]
        let delay = delays[min(attempt, delays.count - 1)]
        let finish: (String) -> Void = { [weak self, weak w] raw in
            guard let self, self.loginTokens[id] == token else { return }
            self.loginTokens.removeValue(forKey: id)
            self.loginProbeBusy.remove(id)
            guard let w, self.webViews[id] === w, let idx = self.accounts.firstIndex(where: { $0.storeID == id }),
                  self.current == idx, self.window.isVisible, !self.window.isMiniaturized else {
                self.loginProbeAt.removeValue(forKey: id); return
            }
            let state = ["signedIn", "signedOut"].contains(raw) ? raw : "unknown"
            // Require two consecutive signed-out observations before marking an already logged-in account out.
            let confirmed = state == "signedOut" && self.accounts[idx].loggedIn &&
                self.loginStates[id] != "pendingOut" ? "pendingOut" : state
            let prior = self.loginStates[id]
            self.loginStates[id] = confirmed
            emit("LOGIN_UI state=\(confirmed == "pendingOut" ? "unknown" : confirmed)")
            emit("LOGIN_SLOT slot=\(self.accounts[idx].slot) state=\(confirmed) attempt=\(attempt + 1)")
            var changed = false
            if confirmed == "signedIn" || confirmed == "signedOut" {
                let signed = confirmed == "signedIn"
                self.lastProbe[id] = signed
                if self.accounts[idx].loggedIn != signed {
                    self.accounts[idx].loggedIn = signed
                    changed = true
                }
                if !signed && (!self.accounts[idx].fingerprint.isEmpty || !self.accounts[idx].fpItems.isEmpty) {
                    self.accounts[idx].fingerprint = ""; self.accounts[idx].fpItems = []; changed = true
                }
                if changed { Store.save(self.accounts) }
                if signed {
                    self.scheduleFingeremit(for: idx)
                    self.scheduleAvatarCapture(for: idx)
                }
            }
            if changed || prior != confirmed { self.rebuildCards() }
            self.statusLabel.stringValue = self.subtitle(for: idx)
            if confirmed == "unknown" || confirmed == "pendingOut" || (confirmed == "signedOut" && attempt == 0) {
                if attempt + 1 < delays.count {
                    self.scheduleLoginProbe(for: idx, force: true, attempt: attempt + 1)
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay + 10) { finish("unknown") }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak w] in
            guard let self, self.loginTokens[id] == token else { return }
            guard let w, self.webViews[id] === w, self.accounts.indices.contains(self.current),
                  self.accounts[self.current].storeID == id, self.window.isVisible,
                  isMuseHost(w.url?.host) else { finish("unknown"); return }
            guard !w.isLoading else { finish("unknown"); return }
            w.callAsyncJavaScript(self.loginProbeJS, arguments: [:], in: nil, in: .page) { result in
                switch result {
                case .success(let value): finish(value as? String ?? "unknown")
                case .failure: finish("unknown")
                }
            }
        }
    }

    func startLoginRefreshTimer() {
        loginRefreshTimer?.invalidate()
        guard !DEMO else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            guard let self, self.window.isKeyWindow, self.accounts.indices.contains(self.current) else { return }
            self.scheduleLoginProbe(for: self.current)
        }
        timer.tolerance = 5
        loginRefreshTimer = timer
    }

    /// 抽一幀 AI 夥伴的動畫當卡片頭像。
    ///
    /// Muse 前端沒有使用者照片，但每個帳號的 `<video>` 形象不同（實測 甲＝白色絨毛、
    /// 乙＝黑貓），而且同一帳號跨次抽到的影格一致，所以拿它當「這個帳號的臉」。
    /// 只在**已登入**時抓：未登入的登入頁顯示的是通用形象，不是這個帳號的。
    func scheduleAvatarCapture(for index: Int, attempt: Int = 0) {
        if DEMO { return }        // 示範模式沒有真的頁面，頭像是直接放進快取目錄的
        guard accounts.indices.contains(index) else { return }
        let acc = accounts[index]
        guard acc.loggedIn else { return }
        let storeID = acc.storeID
        if !avatarForce, AvatarStore.image(for: storeID) != nil { return }
        // 隱藏的 WebView 不會解碼影片（videoWidth 永遠 0），必須是顯示中的那個
        guard let w = webViews[storeID], isMuseHost(w.url?.host), w.window != nil else { return }
        guard !avatarBusy.contains(storeID) else { return }
        if let t = avatarAt[storeID], Date().timeIntervalSince(t) < 60 { return }
        avatarBusy.insert(storeID)
        avatarAt[storeID] = Date()

        let delay: TimeInterval = attempt == 0 ? 8 : 5
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak w] in
            guard let self, let w, isMuseHost(w.url?.host) else {
                self?.avatarBusy.remove(storeID)
                return
            }
            w.callAsyncJavaScript(self.avatarJS, arguments: [:], in: nil, in: .page) { r in
                self.avatarBusy.remove(storeID)
                guard case .success(let v) = r, let text = v as? String,
                      let data = text.data(using: .utf8),
                      let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                    emit("AVATAR_ERR \(r)")
                    return
                }
                guard (obj["ok"] as? Bool) == true,
                      let url = obj["url"] as? String,
                      let png = AvatarStore.decodeDataURL(url) else {
                    let why = (obj["why"] as? String) ?? "?"
                    if attempt < 2, let idx = self.accounts.firstIndex(where: { $0.storeID == storeID }) {
                        emit("AVATAR_RETRY store=\(storeID.prefix(8)) why=\(why) attempt=\(attempt + 1)")
                        self.avatarAt.removeValue(forKey: storeID)   // 重試要繞過 60 秒節流
                        self.scheduleAvatarCapture(for: idx, attempt: attempt + 1)
                    } else {
                        emit("AVATAR_GIVEUP store=\(storeID.prefix(8)) why=\(why)")
                    }
                    return
                }
                guard AvatarStore.save(png: png, for: storeID) else { return }
                let name = self.accounts.first(where: { $0.storeID == storeID })?.name ?? "?"
                emit("AVATAR name=\(name) bytes=\(png.count) vw=\(obj["vw"] ?? 0) vh=\(obj["vh"] ?? 0) crop=\(obj["crop"] ?? "?") at=\(AvatarStore.file(for: storeID).lastPathComponent)")
                self.rebuildCards()
            }
        }
    }

    /// 抓 `<video>` 的一幀，正方形裁切到頭部後縮成 128×128。
    ///
    /// 不能固定比例：實測兩個形象在畫面裡的大小差很多（白絨毛頭寬約 0.62×畫面、
    /// 黑貓約 0.67×畫面，而且垂直位置不同）。所以先用亮度掃出角色的包圍盒，
    /// 再以「頭寬」決定正方形邊長，臉就一定會落在圓心而不是偏一邊。
    private let avatarJS = """
    return await (async () => {
      const vs = [...document.querySelectorAll('video')].filter(v => v.videoWidth > 0);
      if (!vs.length) return JSON.stringify({ ok: false, why: 'no-video' });
      vs.sort((a, b) => b.videoWidth * b.videoHeight - a.videoWidth * a.videoHeight);
      const v = vs[0];
      if (v.readyState < 2) return JSON.stringify({ ok: false, why: 'rs' + v.readyState });
      const w = v.videoWidth, h = v.videoHeight;

      // 影片背景是純黑，用亮度掃出角色邊界（每 2px 取樣，720×720 約 13 萬次）
      let minX = w, minY = h, maxX = -1, maxY = -1;
      const probe = document.createElement('canvas');
      probe.width = w; probe.height = h;
      const g0 = probe.getContext('2d', { willReadFrequently: true });
      try {
        g0.drawImage(v, 0, 0, w, h);
        const d = g0.getImageData(0, 0, w, h).data;
        for (let y = 0; y < h; y += 2) {
          for (let x = 0; x < w; x += 2) {
            const i = (y * w + x) * 4;
            if (d[i + 3] > 20 && (d[i] + d[i + 1] + d[i + 2]) > 60) {
              if (x < minX) minX = x;
              if (x > maxX) maxX = x;
              if (y < minY) minY = y;
              if (y > maxY) maxY = y;
            }
          }
        }
      } catch (e) {
        minX = -1;
      }

      let side, sx, sy;
      if (maxX > 0 && maxX - minX > w * 0.2) {
        const bw = maxX - minX;                       // 頭（含耳朵）的寬度
        side = Math.round(Math.min(Math.min(w, h), bw * 1.04));
        const cx = (minX + maxX) / 2;
        sx = Math.round(cx - side / 2);
        sy = Math.round(minY - side * 0.06);          // 頭頂留一點空隙，別貼邊
      } else {
        side = Math.round(Math.min(w, h) * 0.72);     // 掃不到就退回固定比例
        sx = Math.round(w / 2 - side / 2);
        sy = Math.round(h * 0.5 - side / 2);
      }
      sx = Math.max(0, Math.min(w - side, sx));
      sy = Math.max(0, Math.min(h - side, sy));

      const c = document.createElement('canvas');
      c.width = c.height = 128;
      const g = c.getContext('2d');
      try {
        g.drawImage(v, sx, sy, side, side, 0, 0, 128, 128);
      } catch (e) {
        return JSON.stringify({ ok: false, why: 'draw:' + String(e) });
      }
      return JSON.stringify({ ok: true, url: c.toDataURL('image/png'),
                              vw: w, vh: h, crop: [sx, sy, side] });
    })();
    """

    var avatarForce: Bool { ProcessInfo.processInfo.environment["MUSE_AVATAR_FORCE"] == "1" }

    /// 比對對話列表指紋，找出「登入同一個 Muse 帳號」的重複項。
    /// 回傳 [重複者索引: 最早那個索引]，以編號小者為基準。
    func duplicateMap() -> [Int: Int] {
        let order = accounts.indices.sorted { accounts[$0].slot < accounts[$1].slot }
        var result: [Int: Int] = [:]
        for (pos, idx) in order.enumerated() where accounts[idx].hasUsableFp && loginStates[accounts[idx].storeID] == "signedIn" {
            // 跟編號較小的帳號比，第一個像的就是「原帳號」
            for prev in order.prefix(pos) where loginStates[accounts[prev].storeID] == "signedIn" && accounts[idx].sameAccount(as: accounts[prev]) {
                result[idx] = prev
                break
            }
        }
        return result
    }

    func rebuildCards() {
        for v in cardStack.arrangedSubviews {
            cardStack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
        // 徽章用「帳號在 accounts 陣列中的固定位置」，換組不會改編號
        var temp = [AccountCard?](repeating: nil, count: accounts.count)
        var lastGroup = ""
        let dups = duplicateMap()
        for idx in visualOrder {
            let acc = accounts[idx]
            if acc.group != lastGroup {
                cardStack.addArrangedSubview(SectionHeader(acc.group))
                lastGroup = acc.group
            }
            let dup = dups[idx].map { (slot: accounts[$0].slot, name: accounts[$0].name) }
            let card = AccountCard(account: acc, index: acc.slot - 1, shortcutModifier: "⌘", duplicateOf: dup, loginState: loginStates[acc.storeID] ?? "unknown")
            card.onClick = { [weak self] in self?.select(idx) }
            card.isSelected = (idx == current)
            temp[idx] = card
            cardStack.addArrangedSubview(card)
        }
        cards = temp.compactMap { $0 }
        countBadge.text = "\(accounts.count)"
    }

    func updateCount() {
        countBadge.text = "\(accounts.count)"
    }

    // MARK: 切換

    func select(_ index: Int) {
        guard index >= 0 && index < accounts.count else { return }
        if accounts.indices.contains(current), current != index {
            cancelLoginProbe(accounts[current].storeID)
            lastActiveAt[accounts[current].storeID] = Date()
        }
        current = index
        hiddenSince = nil
        for (i, card) in cards.enumerated() { card.isSelected = (i == index) }
        contentHost.subviews.forEach { $0.removeFromSuperview() }

        let w = webView(for: index)
        w.translatesAutoresizingMaskIntoConstraints = false
        contentHost.addSubview(w)
        NSLayoutConstraint.activate([
            w.topAnchor.constraint(equalTo: contentHost.topAnchor),
            w.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor),
            w.trailingAnchor.constraint(equalTo: contentHost.trailingAnchor),
            w.bottomAnchor.constraint(equalTo: contentHost.bottomAnchor),
        ])
        // 換帳號時舊 WebView 被 removeFromSuperview，第一響應者會退回視窗本身，
        // 這時 ⌘V 找不到人接（畫面看起來正常，貼上就是沒反應）。
        // 明確把焦點交還給新的 WebView；WKWebView 會在內部轉給 WKContentView，
        // 它記得的 DOM 焦點（例如上次停在輸入框）也一併回來。
        window.makeFirstResponder(w)
        if w.url == nil {
            if DEMO { w.loadHTMLString("<html><body><textarea></textarea></body></html>", baseURL: nil) }
            else { w.load(URLRequest(url: url)) }
        }
        lastActiveAt[accounts[index].storeID] = Date()   // 這個帳號現在是「在用」，不准被釋放
        scheduleFingeremit(for: index)
        scheduleLoginProbe(for: index, force: true)
        scheduleAvatarCapture(for: index)
        window.title = "MuseDock — \(accounts[index].name)"
        statusLabel.stringValue = subtitle(for: index)
        scheduleComposerFocus(for: index)
        if idleReleaseAfter == 0 { releaseIdleWebViews() }
        if KEYTEST {
            reportKeyRoute("idx=\(index) slot=\(accounts[index].slot) t=0")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                self?.reportKeyRoute("idx=\(index) t=+0.6s")
            }
        }
    }

    /// 自檢：⌘V 這條路徑上有沒有人接。要兩件事同時成立才會貼得上——
    /// ① 選單裡有一個 keyEquivalent 是 ⌘V 的項目（沒有就永遠收不到這顆鍵）
    /// ② 第一響應者是（或落在）WebView 裡（不是就沒人執行 paste:）
    func reportKeyRoute(_ tag: String) {
        var pasteFound = false
        for top in NSApp.mainMenu?.items ?? [] {
            guard let sub = top.submenu else { continue }
            for mi in sub.items where mi.keyEquivalent == "v"
                && mi.keyEquivalentModifierMask == [.command] { pasteFound = true }
        }
        let fr = window.firstResponder
        var inWeb = false
        var cur: NSView? = fr as? NSView
        var path: [String] = []
        while let v = cur {
            path.append(String(describing: type(of: v)))
            if v is WKWebView { inWeb = true; break }
            cur = v.superview
        }
        let chain = path.isEmpty ? "nil" : path.joined(separator: " < ")
        emit("KEYTEST \(tag) pasteMenu=\(pasteFound ? "OK" : "MISSING") inWebView=\(inWeb) responder=\(chain)")
    }

    /// 自檢：真的走一次貼上。造一個 contenteditable、把一段字塞進系統剪貼板，
    /// 再用 sendAction 從第一響應者沿回應鏈找 paste:——這正是選單分發 ⌘V 的路徑。
    /// 能貼進去才算真的修好了，光看 firstResponder 不算。
    /// 自檢：真的走一次貼上。先備份剪貼板，結束後還原——不要毀掉使用者正在用的內容。
    func pasteProbe(tag: String, _ completion: @escaping (Bool) -> Void) {
        guard accounts.indices.contains(current), let w = webViews[accounts[current].storeID] else {
            emit("PASTETEST tag=\(tag) result=FAIL why=no-webview"); completion(false); return
        }
        let pb = NSPasteboard.general
        let saved = pb.string(forType: .string)
        let token = "MUSE-PASTE-\(Int.random(in: 1000...9999))"
        pb.clearContents()
        pb.setString(token, forType: .string)
        func restoreClipboard() {
            pb.clearContents()
            if let saved { pb.setString(saved, forType: .string) }
        }
        let mk = """
        (function(){
          if (!document.body) return 'nobody';
          var d = document.getElementById('__md_probe');
          if (!d) {
            d = document.createElement('div');
            d.id = '__md_probe';
            d.setAttribute('contenteditable', 'true');
            d.style.cssText = 'position:fixed;left:6px;top:6px;width:260px;height:30px;'
              + 'z-index:2147483647;outline:none;background:transparent;color:transparent;';
            document.body.appendChild(d);
          }
          d.focus();
          var r = document.createRange();
          r.selectNodeContents(d); r.collapse(false);
          var s = window.getSelection(); s.removeAllRanges(); s.addRange(r);
          return document.activeElement === d ? 'focused' : 'nofocus';
        })()
        """
        w.evaluateJavaScript(mk) { focusState, err in
            guard (focusState as? String) == "focused" else {
                restoreClipboard()
                emit("PASTETEST tag=\(tag) token=\(token) focus=\(focusState ?? "nil") err=\(err?.localizedDescription ?? "-") result=FAIL")
                completion(false)
                return
            }
            // 這一行就是「編輯 → 貼上」被按下時系統做的事。
            // 收件人明確指定第一響應者，不用 to: nil：to: nil 是從「key window 的
            // 響應鏈」起算，而 macOS 14 起背景啟動的行程拿不到自行激活權，
            // window 不是 key 就無條件回 false——於是「測試環境沒焦點」會被誤讀成
            // 「貼上壞了」。指定第一響應者走的是同一條鏈，只是不看誰是 key。
            let target = self.window.firstResponder
            let dispatched = NSApp.sendAction(#selector(NSText.paste(_:)), to: target, from: nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                w.evaluateJavaScript("(document.getElementById('__md_probe')||{}).innerText||''") { v, _ in
                    restoreClipboard()
                    let got = (v as? String) ?? ""
                    let ok = got == token
                    emit("PASTETEST tag=\(tag) token=\(token) dispatched=\(dispatched) key=\(NSApp.keyWindow != nil) fr=\(target.map { String(describing: type(of: $0)) } ?? "nil") got=\(got.prefix(40)) result=\(ok ? "PASS" : "FAIL")")
                    completion(ok)
                }
            }
        }
    }

    func pasteSelfTest(delay: Double) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.pasteProbe(tag: "keytest") { ok in
                // 跑完就結束。否則 ROADMAP 裡那行「… | grep PASTETEST」永遠不返回
                // （只能靠外層 sleep + kill 兜，release.sh 就是這樣），
                // 排進每週自動化後會把整條流程卡在一個不會退出的行程上。
                emit("KEYTEST done result=\(ok ? "PASS" : "FAIL")")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { exit(ok ? 0 : 1) }
            }
        }
    }

    /// 自檢：把 DOM 焦點打成 body（模擬頁面重繪後失焦），再走一次真正的
    /// 「編輯 → 貼上」路徑（`pasteIntoPage`），看內容有沒有落到輸入框。
    /// 用注入的透明 textarea 當落點，不去動真實帳號的 composer 草稿。
    func pasteViaMenuProbe(tag: String, noBlur: Bool = false, _ completion: @escaping (Bool) -> Void) {
        guard accounts.indices.contains(current), let w = webViews[accounts[current].storeID] else {
            emit("PASTEMENU tag=\(tag) result=FAIL why=no-webview"); completion(false); return
        }
        let pb = NSPasteboard.general
        let saved = pb.string(forType: .string)
        let token = "MUSE-MENU-\(Int.random(in: 1000...9999))"
        let mk = """
        (function(){
          var d = document.getElementById('__md_ta');
          if (!d) {
            d = document.createElement('textarea');
            d.id = '__md_ta';
            d.style.cssText = 'position:fixed;left:0;top:0;width:900px;height:700px;'
              + 'opacity:0.02;z-index:2147483646;border:0;padding:0;background:transparent;color:transparent;';
            document.body.appendChild(d);
          }
          if (!\(noBlur ? "true" : "false") && document.activeElement && document.activeElement.blur) {
            document.activeElement.blur();
          }
          if (\(noBlur ? "true" : "false")) d.focus();
          return document.activeElement ? document.activeElement.tagName : 'nil';
        })()
        """
        w.evaluateJavaScript(mk) { before, _ in
            pb.clearContents()
            pb.setString(token, forType: .string)
            emit("PASTEMENU tag=\(tag) after-blur=\(before ?? "nil")")
            self.pasteIntoPage(nil)                 // ← 生產路徑：選單「貼上」
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                let read = """
                (function(){
                  var ta = document.getElementById('__md_ta');
                  var el = document.querySelector('textarea,[contenteditable="true"],[role="textbox"]');
                  var other = (el && el.id !== '__md_ta')
                    ? String(el.value !== undefined ? el.value : el.innerText).slice(-60) : '';
                  return JSON.stringify({ ta: ta ? ta.value.slice(-60) : '', other: other });
                })()
                """
                w.evaluateJavaScript(read) { v, _ in
                    pb.clearContents()
                    if let saved { pb.setString(saved, forType: .string) }
                    w.evaluateJavaScript("(function(){var e=document.getElementById('__md_ta'); if(e)e.remove();})()") { _, _ in }
                    let raw = (v as? String) ?? ""
                    let ok = raw.contains(token)
                    emit("PASTEMENU tag=\(tag) token=\(token) landed=\(ok) where=\(raw) result=\(ok ? "PASS" : "FAIL")")
                    completion(ok)
                }
            }
        }
    }

    /// 看 DOM 焦點現在停在哪：`input:…` 才算「可以直接貼」。
    func probeFocus(_ completion: @escaping (String) -> Void) {
        guard accounts.indices.contains(current), let w = webViews[accounts[current].storeID] else {
            completion("no-webview"); return
        }
        let js = """
        const ae = document.activeElement;
        if (!ae) return 'no-active';
        const tag = ae.tagName + (ae.isContentEditable ? '[ce]' : '');
        return (ae.isContentEditable || /^(TEXTAREA|INPUT)$/.test(ae.tagName))
          ? 'input:' + tag : 'other:' + tag;
        """
        w.callAsyncJavaScript(js, arguments: [:], in: nil, in: .page) { r in
            switch r {
            case .success(let v): completion((v as? String) ?? "?")
            case .failure(let e): completion("err:\(e.localizedDescription.prefix(40))")
            }
        }
    }

    /// 自檢：走一遍「⌘n → selectBySlot → performSlotSwitch → select」鏈路，
    /// 驗證 Chrome 式切換：① 正常情況切到 slot n；② 即使注入 contenteditable
    /// 並聚焦（輸入框有焦點），照樣切到指定 slot——不再「輸入框放行」。
    func hotKeySelfTest(_ completion: @escaping () -> Void) {
        let startSlot = accounts[current].slot
        let targetSlot = accounts.map(\.slot).sorted().first(where: { $0 != startSlot }) ?? startSlot

        // 第一段：直接切到 targetSlot
        let before = self.current
        performSlotSwitch(targetSlot)
        let after = self.current
        let ok1 = after != before && self.accounts[after].slot == targetSlot
        emit("HOTKEY_TEST#1 slot=\(targetSlot) before=\(self.accounts[before].name) after=\(self.accounts[after].name) result=\(ok1 ? "PASS" : "FAIL")（正常切換）")

        // 第二段：注入 contenteditable 並聚焦（模擬輸入框有焦點）→ 仍應照切。
        // 頁面（Next.js SPA）載入慢，body 可能還沒就緒，所以帶重試。
        func tryInject(attempt: Int) {
            guard let w = self.webViews[self.accounts[self.current].storeID] else {
                completion(); return
            }
            let mk = """
            (function(){
              if (!document.body) return 'nobody';
              var d = document.getElementById('__md_hk_probe');
              if (!d) {
                d = document.createElement('div');
                d.id = '__md_hk_probe';
                d.setAttribute('contenteditable', 'true');
                d.style.cssText = 'position:fixed;left:6px;top:6px;width:200px;height:26px;z-index:2147483647;';
                document.body.appendChild(d);
              }
              d.focus();
              return document.activeElement === d ? 'focused' : 'nofocus';
            })()
            """
            w.evaluateJavaScript(mk) { [weak self] state, err in
                guard let self else { return }
                if state as? String != "focused", attempt < 5 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { tryInject(attempt: attempt + 1) }
                    return
                }
                let before = self.current
                self.performSlotSwitch(startSlot)
                let after = self.current
                let ok = after != before && self.accounts[after].slot == startSlot
                emit("HOTKEY_TEST#2 inject=\(state ?? "?") focus=input slot=\(startSlot) after=\(self.accounts[after].name) result=\(ok ? "PASS" : "FAIL")（輸入框有焦點仍切換）")
                completion()
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { tryInject(attempt: 0) }
    }

    /// 全域熱鍵 ⌘n 的入口：MuseDock 在前台就切到 slot n。
    ///
    /// 刻意「不查」輸入框焦點：Chrome 的 ⌘1–9 切分頁是無視輸入框的（在網址列或
    /// 頁面輸入框裡按 ⌘1 照樣切分頁），這正是使用者要的 Chrome 式行為。Muse 是
    /// 聊天 App，composer 幾乎永遠聚焦，若做「輸入框放行」會導致熱鍵在日常使用中
    /// 完全無效——這就是之前「前台不能切換」的真正原因。
    func selectBySlot(_ n: Int) {
        guard NSApp.isActive else { return }   // 非前台不響應，把 ⌘n 還給別的 App
        performSlotSwitch(n)
    }

    /// 真正執行切換（不含前台判斷），供自測直接呼叫。
    func performSlotSwitch(_ n: Int) {
        guard let idx = accounts.firstIndex(where: { $0.slot == n }) else { return }
        select(idx)
    }

    // MARK: 輸入焦點（v0.17）

    /// 把 DOM 焦點放回輸入框。`⌘V` 只認 DOM 焦點，光把 AppKit 的第一響應者
    /// 交給 WebView 是不夠的：DOM 焦點停在 body 時，WebKit 會把內容貼進 body，
    /// 看起來就是「沒反應」。聊天介面只有一個 composer，取面積最大的可見輸入區。
    ///
    /// 三種情況直接放行不搶：已經在輸入框、使用者已經點在別的元素上、
    /// 頁面根本沒有輸入框（未登入／還在載入）。
    let composerJS = """
    return await (async () => {
      const vis = e => {
        const r = e.getBoundingClientRect();
        if (r.width < 40 || r.height < 8) return false;
        const s = getComputedStyle(e);
        return s.visibility !== 'hidden' && s.display !== 'none' && Number(s.opacity || 1) > 0.01;
      };
      const ae = document.activeElement;
      if (ae && (ae.isContentEditable || /^(TEXTAREA|INPUT)$/.test(ae.tagName))) return 'already';
      if (ae && ae !== document.body && ae !== document.documentElement) return 'skip:user-active';
      const sel = '[contenteditable="true"],[contenteditable=""],textarea,[role="textbox"]';
      const cands = [...document.querySelectorAll(sel)].filter(vis);
      if (!cands.length) return 'none';
      const area = e => { const r = e.getBoundingClientRect(); return r.width * r.height; };
      cands.sort((a, b) => area(b) - area(a));
      const el = cands[0];
      try { el.focus({ preventScroll: true }); } catch (_) { el.focus(); }
      // 游標放末尾，不然貼上的字會插在既有內容最前面
      try {
        const r = document.createRange();
        r.selectNodeContents(el); r.collapse(false);
        const s = window.getSelection(); s.removeAllRanges(); s.addRange(r);
      } catch (_) {}
      const back = document.activeElement;
      return (back === el || el.contains(back)) ? 'focused' : 'focus-failed';
    })();
    """

    /// 跟 `composerJS` 只差一件事：這裡是使用者**主動按 ⌘V**，意圖明確，
    /// 所以「已經點在別的元素上」也照樣搶回輸入框；其餘判斷完全一樣。
    let pasteJS = """
    return await (async () => {
      const vis = e => {
        const r = e.getBoundingClientRect();
        if (r.width < 40 || r.height < 8) return false;
        const s = getComputedStyle(e);
        return s.visibility !== 'hidden' && s.display !== 'none' && Number(s.opacity || 1) > 0.01;
      };
      const ae = document.activeElement;
      if (ae && (ae.isContentEditable || /^(TEXTAREA|INPUT)$/.test(ae.tagName))) return 'already';
      const sel = '[contenteditable="true"],[contenteditable=""],textarea,[role="textbox"]';
      const cands = [...document.querySelectorAll(sel)].filter(vis);
      if (!cands.length) return 'none';
      const area = e => { const r = e.getBoundingClientRect(); return r.width * r.height; };
      cands.sort((a, b) => area(b) - area(a));
      const el = cands[0];
      try { el.focus({ preventScroll: true }); } catch (_) { el.focus(); }
      try {
        if (el.tagName === 'TEXTAREA' || el.tagName === 'INPUT') {
          el.setSelectionRange(el.value.length, el.value.length);
        } else {
          const r = document.createRange();
          r.selectNodeContents(el); r.collapse(false);
          const s = window.getSelection(); s.removeAllRanges(); s.addRange(r);
        }
      } catch (_) {}
      const back = document.activeElement;
      const rc = el.getBoundingClientRect();
      const desc = el.tagName + (el.id ? '#' + el.id : '')
        + ' ' + Math.round(rc.width) + 'x' + Math.round(rc.height);
      return ((back === el || el.contains(back)) ? 'focused ' : 'focus-failed ') + desc;
    })();
    """

    /// `⌘V` 的真正入口。
    ///
    /// WebKit 只把內容貼到「有 DOM 焦點」的元素；切換帳號或頁面重繪之後
    /// `activeElement` 會退回 `<body>`，那時 `paste:` 表面上有執行、實際上什麼都沒發生。
    /// 與其去猜「什麼時候會掉焦點」，不如在按下的這一刻先確保游標在輸入框，再原樣轉發
    /// `paste:`——這條路徑與使用者手動點輸入框再按 ⌘V 完全等價。
    @objc func pasteIntoPage(_ sender: Any?) {
        var insideWeb = false
        var cur = window.firstResponder as? NSView
        while let v = cur {
            if v is WKWebView { insideWeb = true; break }
            cur = v.superview
        }
        // 焦點不在網頁裡（側欄改名、搜尋框等原生控件）→ 一個字都不干預
        guard insideWeb, accounts.indices.contains(current),
              let w = webViews[accounts[current].storeID] else {
            forwardPaste(); return
        }
        let id = accounts[current].storeID
        let changeCount = NSPasteboard.general.changeCount
        var forwarded = false
        func forwardOnce() {
            guard !forwarded else { return }
            forwarded = true
            guard self.accounts.indices.contains(self.current), self.accounts[self.current].storeID == id,
                  self.webViews[id] === w, w.window === self.window, self.window.isKeyWindow,
                  NSPasteboard.general.changeCount == changeCount else { return }
            var responder = self.window.firstResponder as? NSView
            while let v = responder, v !== w { responder = v.superview }
            guard responder === w else { return }
            self.forwardPaste()
        }
        w.callAsyncJavaScript(pasteJS, arguments: [:], in: nil, in: .page) { r in
            var wait = 0.5
            switch r {
            case .success(let v):
                let state = (v as? String) ?? "?"
                emit("PASTE_ROUTE focus=\(state)")
                // 焦點本來就在輸入框 → EditorState 是對的，立刻貼，不讓使用者等
                if state.hasPrefix("already") { wait = 0 }
            case .failure(let e):
                emit("PASTE_ROUTE js=\(e.localizedDescription.prefix(40))")
            }
            // 剛改過焦點的話，WebKit 內部的 EditorState 要一次 IPC 往返才跟上；
            // 立刻 paste: 會貼到舊位置（實測 0.15s 不夠、0.5s 可以）
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { forwardOnce() }
        }
        // 頁面正在換頁時 JS 可能不回來，別讓 ⌘V 卡住
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { forwardOnce() }
    }

    func forwardPaste() {
        NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: nil)
    }

    /// 重建的帳號要等 SPA 把 composer 畫出來，所以第一次 1.5 秒、之後各隔 3 秒，
    /// 最多三次；`none`（還沒有輸入框）與載入中的錯誤才重試，其餘狀態都算終局。
    func scheduleComposerFocus(for index: Int, attempt: Int = 0) {
        guard !DEMO, !NO_AUTOFOCUS else { return }
        guard accounts.indices.contains(index) else { return }
        let storeID = accounts[index].storeID
        // select 與 didFinish 會各排一次，同一帳號只留最新那個，否則日誌會出現
        // 兩三條同時抵達的 FOCUS，看不出哪次才是有效的
        if attempt == 0 { focusWork[storeID]?.cancel() }
        let delay: Double = attempt == 0 ? 1.5 : 3.0
        let work = DispatchWorkItem { [weak self] in
            guard let self, accounts.indices.contains(self.current), self.current == index,
                  let w = self.webViews[storeID], w.window != nil else { return }
            w.callAsyncJavaScript(self.composerJS, arguments: [:], in: nil, in: .page) { [weak self, weak w] r in
                guard let self, let w, self.webViews[storeID] === w,
                      let idx = self.accounts.firstIndex(where: { $0.storeID == storeID }), idx == self.current else { return }
                let state: String
                switch r {
                case .success(let v): state = (v as? String) ?? "?"
                case .failure(let e): state = "err:\(e.localizedDescription.prefix(50))"
                }
                emit("FOCUS attempt=\(attempt) state=\(state)")
                if (state == "none" || state.hasPrefix("err")), attempt < 2 {
                    self.scheduleComposerFocus(for: idx, attempt: attempt + 1)
                }
            }
        }
        focusWork[storeID] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    // MARK: 省資源（閒置釋放）

    /// tick 取「釋放門檻的 1/5」：預設 10 分鐘 → 每 60 秒掃一次；
    /// 自測設 10 秒 → 每 2 秒掃一次，不必等一分鐘才知道有沒有生效。
    func startIdleTimer() {
        idleTimer?.invalidate()
        guard idleReleaseAfter.isFinite else { return }
        let tick = min(30, max(1, idleReleaseAfter / 5))
        let t = Timer.scheduledTimer(withTimeInterval: tick, repeats: true) { [weak self] _ in
            self?.releaseIdleWebViews()
        }
        t.tolerance = tick * 0.2
        idleTimer = t
        emit("IDLE_TIMER tick=\(tick)s releaseAfter=\(idleReleaseAfter)s")
    }

    func releaseIdleWebViews() {
        guard idleReleaseAfter.isFinite, accounts.indices.contains(current) else { return }
        let now = Date()
        let keep = accounts[current].storeID
        let visible = window.isVisible && !window.isMiniaturized
        if visible { hiddenSince = nil }
        else if hiddenSince == nil { hiddenSince = now }
        for id in Array(webViews.keys) {
            if id == keep {
                guard !visible, let since = hiddenSince, now.timeIntervalSince(since) >= idleReleaseAfter else { continue }
            } else {
                guard now.timeIntervalSince(lastActiveAt[id] ?? now) >= idleReleaseAfter else { continue }
            }
            considerRelease(id)
        }
    }

    private func considerRelease(_ id: String) {
        guard let w = webViews[id], !w.isLoading, releaseChecks[id] == nil,
              DEMO || isMuseHost(w.url?.host) else { return }
        let token = UUID()
        releaseChecks[id] = token
        let stamp = lastActiveAt[id]
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            if self?.releaseChecks[id] == token { self?.releaseChecks.removeValue(forKey: id) }
        }
        let js = """
        if (document.readyState !== 'complete') return false;
        const fields = [...document.querySelectorAll('textarea,input:not([type="hidden"]):not([type="checkbox"]):not([type="radio"]):not([type="button"]):not([type="submit"]):not([type="reset"]),[contenteditable="true"],[role="textbox"]')];
        if (fields.some(e => ((e.value || (e.isContentEditable ? e.innerText : '') || '').trim().length > 0) || (e.files && e.files.length))) return false;
        if (document.querySelector('[aria-busy="true"],[data-state="loading"]')) return false;
        if ([...document.querySelectorAll('button')].some(e => /stop (generating|generation|task|response)|停止(生成|任務|回覆)/i.test(e.getAttribute('aria-label') || e.innerText || ''))) return false;
        return true;
        """
        w.callAsyncJavaScript(js, arguments: [:], in: nil, in: .page) { [weak self, weak w] result in
            guard let self, let w, self.webViews[id] === w, self.releaseChecks[id] == token else { return }
            self.releaseChecks.removeValue(forKey: id)
            guard case .success(let value) = result, value as? Bool == true,
                  self.lastActiveAt[id] == stamp, self.idleReleaseAfter.isFinite,
                  self.accounts.indices.contains(self.current) else { return }
            let isCurrent = self.accounts[self.current].storeID == id
            if isCurrent {
                guard !self.window.isVisible || self.window.isMiniaturized,
                      let since = self.hiddenSince,
                      Date().timeIntervalSince(since) >= self.idleReleaseAfter else { return }
            } else {
                guard let stamp, Date().timeIntervalSince(stamp) >= self.idleReleaseAfter else { return }
            }
            self.releaseWebView(storeID: id, reason: "idle")
        }
    }

    func releaseWebView(storeID: String, reason: String) {
        guard let w = webViews.removeValue(forKey: storeID) else { return }
        w.stopLoading()
        w.navigationDelegate = nil
        w.removeFromSuperview()
        focusWork.removeValue(forKey: storeID)?.cancel()
        loginProbeAt.removeValue(forKey: storeID)
        loginTokens.removeValue(forKey: storeID)
        loginProbeBusy.remove(storeID)
        fpAt.removeValue(forKey: storeID)
        fpBusy.remove(storeID)
        fpTokens.removeValue(forKey: storeID)
        avatarBusy.remove(storeID)
        releaseChecks.removeValue(forKey: storeID)
        lastActiveAt.removeValue(forKey: storeID)
        loginStates.removeValue(forKey: storeID)
        rebuildCards()
        emit("RELEASE reason=\(reason) remain=\(webViews.count)")
        if accounts.indices.contains(current), window.isVisible { statusLabel.stringValue = subtitle(for: current) }
    }

    func runIdleTest() {
        guard accounts.count >= 2 else { emit("IDLE_TEST need two accounts"); exit(9) }
        // 自測要走真實路徑（選單 → 回應鏈），所以視窗必須是 key；
        // 只 orderFront 的話 NSApp.sendAction 找不到 WKContentView，會誤判成「貼不上」。
        window.makeKeyAndOrderFront(nil)
        activateApp()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            emit("IDLE_TEST window key=\(self.window.isKeyWindow) appActive=\(NSApp.isActive)")
        }
        select(0)
        emit("IDLE_TEST step1 select=\(accounts[0].name)")

        // 段 A：沒被釋放的情況下切走再切回，DOM 焦點會不會掉？
        // 這一格決定「每次切換都要補焦點」還是「只有重建才要」。
        DispatchQueue.main.asyncAfter(deadline: .now() + 12) {
            self.probeFocus { s in
                emit("IDLE_TEST focus1 name=\(self.accounts[0].name) after-select=\(s)")
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) {
            emit("IDLE_TEST step2 switch=\(self.accounts[1].name) webViews=\(self.webViews.count)")
            self.select(1)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 22) {
            self.probeFocus { s in
                emit("IDLE_TEST focus2 name=\(self.accounts[1].name) after-switch=\(s)")
            }
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + self.idleReleaseAfter + 25) {
            let names = self.webViews.keys.compactMap { id in
                self.accounts.first(where: { $0.storeID == id })?.name
            }
            emit("IDLE_TEST end webViews=\(self.webViews.count) keep=\(names)")
            let released = self.webViews.count == 1
            emit("IDLE_TEST result1 \(released ? "PASS" : "FAIL")（閒置者已釋放）")

            // 回到被釋放的帳號：cookie 在磁碟上，應該直接載入已登入頁面
            self.lastProbe[self.accounts[0].storeID] = nil      // 清掉舊結果，只認這次探測
            self.select(0)
            emit("IDLE_TEST rehydrate select=\(self.accounts[0].name) webViews=\(self.webViews.count)")

            DispatchQueue.main.asyncAfter(deadline: .now() + 18) {
                let back = self.lastProbe[self.accounts[0].storeID] == true
                emit("IDLE_TEST rehydrate name=\(self.accounts[0].name) loggedIn=\(String(describing: self.lastProbe[self.accounts[0].storeID])) webViews=\(self.webViews.count)")
                emit("IDLE_TEST result2 \(back ? "PASS" : "FAIL")（重建後仍登入）")
                self.probeFocus { s in
                    emit("IDLE_TEST focus3 name=\(self.accounts[0].name) after-rehydrate=\(s)")
                    let focused = s.hasPrefix("input:")
                    emit("IDLE_TEST result3 \(focused ? "PASS" : "FAIL")（重建後游標已在輸入框）")
                    self.pasteProbe(tag: "rehydrate") { ok in
                        emit("IDLE_TEST result4 \(ok ? "PASS" : "FAIL")（重建後直接 ⌘V 貼得上）")
                        // 再把焦點打成 body（頁面重繪後就是這樣），走一次真正的選單路徑
                        self.pasteViaMenuProbe(tag: "body-focus") { menuOK in
                            emit("IDLE_TEST result5 \(menuOK ? "PASS" : "FAIL")（失焦到 body 後 ⌘V 仍貼得上）")
                            self.pasteViaMenuProbe(tag: "already-focus", noBlur: true) { fastOK in
                                emit("IDLE_TEST result6 \(fastOK ? "PASS" : "FAIL")（焦點已在輸入框時直接貼）")
                                exit((released && back && focused && ok && menuOK && fastOK) ? 0 : 7)
                            }
                        }
                    }
                }
            }
        }
    }

    /// 自測：`MUSE_AVATAR_TEST=<slot>` — 先刪掉快取，再載入該帳號，看是否抓得到頭像。
    /// 影格在頁面載入 8 秒後抽，失敗會再試兩次（5 秒間隔），所以等 45 秒才判定。
    func runAvatarTest(slot: Int) {
        guard let idx = accounts.firstIndex(where: { $0.slot == slot }) else {
            emit("AVATAR_TEST no such slot \(slot)"); exit(3)
        }
        window.orderFrontRegardless()       // 影片要真的解碼才抽得到幀
        let storeID = accounts[idx].storeID
        AvatarStore.remove(for: storeID)
        avatarAt.removeValue(forKey: storeID)
        select(idx)
        emit("AVATAR_TEST start slot=\(slot) name=\(accounts[idx].name) loggedIn=\(accounts[idx].loggedIn)")
        emit("AVATAR_TEST dir=\(AvatarStore.dir.path)")

        DispatchQueue.main.asyncAfter(deadline: .now() + 45) {
            let f = AvatarStore.file(for: storeID)
            let exists = FileManager.default.fileExists(atPath: f.path)
            let bytes = (try? Data(contentsOf: f))?.count ?? 0
            emit("AVATAR_TEST file=\(f.lastPathComponent) exists=\(exists) bytes=\(bytes) cacheCount=\(AvatarStore.count()) visible=\(self.window.isVisible)")
            let ok = exists && bytes > 1000 && AvatarStore.image(for: storeID) != nil
            emit("AVATAR_TEST result \(ok ? "PASS" : "FAIL")")
            exit(ok ? 0 : 9)
        }
    }

    func webView(for index: Int) -> WKWebView {
        let acc = accounts[index]
        if let w = webViews[acc.storeID] { return w }
        let cfg = WKWebViewConfiguration()
        if DEMO { cfg.websiteDataStore = .nonPersistent() }
        else if let id = UUID(uuidString: acc.storeID) { cfg.websiteDataStore = WKWebsiteDataStore(forIdentifier: id) }
        else { cfg.websiteDataStore = .nonPersistent() }
        cfg.defaultWebpagePreferences.allowsContentJavaScript = true
        if PROBE_MODE {
            let probe = """
            window.__errs = [];
            window.addEventListener('error', function(e){ try { window.__errs.push('error: ' + (e.message||'') + ' @' + (e.filename||'').split('/').pop() + ':' + (e.lineno||0)); } catch(_){} }, true);
            window.addEventListener('unhandledrejection', function(e){ try { window.__errs.push('reject: ' + (e.reason && e.reason.message ? e.reason.message : String(e.reason))); } catch(_){} });
            (function(){ var oe = console.error; console.error = function(){ try { window.__errs.push('cerr: ' + Array.prototype.map.call(arguments, function(x){ try { return typeof x === 'string' ? x : (x && x.message) || JSON.stringify(x); } catch(_) { return String(x); } }).join(' ')); } catch(_){}; return oe.apply(console, arguments); }; })();
            """
            cfg.userContentController.addUserScript(WKUserScript(source: probe,
                injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        let w = WKWebView(frame: .zero, configuration: cfg)
        if let ua = ProcessInfo.processInfo.environment["MUSE_UA"] { w.customUserAgent = ua }
        w.navigationDelegate = self
        w.allowsBackForwardNavigationGestures = true
        webViews[acc.storeID] = w
        lastActiveAt[acc.storeID] = Date()
        if webViews.count > 1 { emit("WEBVIEW rebuilt name=\(acc.name) total=\(webViews.count)") }
        return w
    }

    // MARK: 空狀態

    func showEmptyState() {
        contentHost.subviews.forEach { $0.removeFromSuperview() }
        let box = NSView()
        box.translatesAutoresizingMaskIntoConstraints = false
        contentHost.addSubview(box)

        let avatar = AvatarView(name: "Muse", diameter: 68)
        let title = NSTextField(labelWithString: "Muse · Meta")
        title.font = .systemFont(ofSize: 17, weight: .semibold)
        title.textColor = .labelColor
        let sub = NSTextField(wrappingLabelWithString: "從左側選擇帳號開始對話，或新增一個獨立隔離空間。")
        sub.font = .systemFont(ofSize: 12)
        sub.textColor = .secondaryLabelColor
        sub.alignment = .center
        sub.maximumNumberOfLines = 2
        let btn = AccentButton("新增 Muse 帳號", symbol: "plus", fontSize: 12.5, height: 30,
                               target: self, action: #selector(addAccount))

        let stack = NSStackView(views: [avatar, title, sub, btn])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 12
        stack.setCustomSpacing(18, after: title)
        stack.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(stack)

        NSLayoutConstraint.activate([
            box.topAnchor.constraint(equalTo: contentHost.topAnchor),
            box.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor),
            box.trailingAnchor.constraint(equalTo: contentHost.trailingAnchor),
            box.bottomAnchor.constraint(equalTo: contentHost.bottomAnchor),
            stack.centerXAnchor.constraint(equalTo: box.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: box.centerYAnchor, constant: -30),
            sub.widthAnchor.constraint(lessThanOrEqualToConstant: 320),
        ])
        window.title = "MuseDock"
    }

    // MARK: 選單

    func buildMenu() {
        let main = NSMenu()

        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        let auto = NSMenuItem(title: launchAtLoginTitle, action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        auto.target = self
        auto.state = launchAtLogin ? .on : .off
        appMenu.addItem(auto)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "結束 MuseDock", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu

        // 「編輯」選單：⌘C／⌘V／⌘X／⌘A／⌘Z 這些標準快捷鍵不是鍵盤事件直接送上門的，
        // 它們靠選單項的 keyEquivalent 由 NSMenu.performKeyEquivalent 發給第一響應者。
        // 少了這一層，WebView 裡選字複製看起來正常，貼上卻完全沒反應。
        // target 一律留 nil：讓回應鏈自己找 WKWebView 內部的 WKContentView。
        let editItem = NSMenuItem()
        main.addItem(editItem)
        let editMenu = NSMenu(title: "編輯")
        editMenu.addItem(withTitle: "復原", action: Selector(("undo:")), keyEquivalent: "z")
        let redoItem = NSMenuItem(title: "重做", action: Selector(("redo:")), keyEquivalent: "z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redoItem)
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "剪下", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "複製", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        // 貼上不直接交給 WKContentView，理由見 pasteIntoPage(_:)
        let pasteItem = NSMenuItem(title: "貼上", action: #selector(pasteIntoPage(_:)), keyEquivalent: "v")
        pasteItem.target = self
        editMenu.addItem(pasteItem)
        editMenu.addItem(withTitle: "全選", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu

        let acctItem = NSMenuItem()
        main.addItem(acctItem)
        let acctMenu = NSMenu(title: "帳號")
        let dups = duplicateMap()
        for idx in visualOrder where accounts[idx].slot <= 9 {
            let acc = accounts[idx]
            var title = "\(acc.name)（\(acc.group)）"
            if let d = dups[idx] { title += "⚠︎ 疑似同 \(accounts[d].slot) 號" }
            title += "　⌘\(acc.slot)"
            // keyEquivalent 留空：⌘n 由 GlobalHotKeys（Carbon 全域熱鍵）統一接管，
            // 否則選單會搶在熱鍵之前處理 ⌘n，造成雙重觸發。
            let it = NSMenuItem(title: title, action: #selector(switchTo(_:)),
                                keyEquivalent: "")
            it.tag = idx
            it.target = self
            acctMenu.addItem(it)
        }
        acctMenu.addItem(.separator())
        let addItem = NSMenuItem(title: "新增帳號…", action: #selector(addAccount), keyEquivalent: "n")
        addItem.target = self
        acctMenu.addItem(addItem)
        acctItem.submenu = acctMenu

        let viewItem = NSMenuItem()
        main.addItem(viewItem)
        let viewMenu = NSMenu(title: "檢視")
        let reload = NSMenuItem(title: "重新載入", action: #selector(reloadPage), keyEquivalent: "r")
        reload.target = self
        viewMenu.addItem(reload)
        let browser = NSMenuItem(title: "在瀏覽器打開", action: #selector(openInBrowser), keyEquivalent: "o")
        browser.target = self
        viewMenu.addItem(browser)
        viewMenu.addItem(.separator())
        let resource = NSMenuItem(title: "記憶體管理", action: nil, keyEquivalent: "")
        let resourceMenu = NSMenu()
        for (label, seconds) in [("極致節省（切換即釋放）", 0), ("閒置 1 分鐘", 60), ("平衡（3 分鐘）", 180), ("閒置 5 分鐘", 300), ("閒置 10 分鐘", 600), ("效能優先（保持載入）", -1)] {
            let item = NSMenuItem(title: label, action: #selector(setMemoryMode(_:)), keyEquivalent: "")
            item.target = self
            item.tag = seconds
            item.state = (seconds < 0 ? !idleReleaseAfter.isFinite : idleReleaseAfter == Double(seconds)) ? .on : .off
            resourceMenu.addItem(item)
        }
        resource.submenu = resourceMenu
        viewMenu.addItem(resource)
        let stats = NSMenuItem(title: "目前資源使用", action: #selector(showResourceUsage), keyEquivalent: "")
        stats.target = self
        viewMenu.addItem(stats)
        viewItem.submenu = viewMenu

        NSApp.mainMenu = main
        if NSApp.isActive && !RESOURCE_SELFTEST { globalHotKeys.register(slots: accounts.map(\.slot)) }
    }

    // MARK: - 選單列常駐

    func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            let cfg = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)
            let img = NSImage(systemSymbolName: "rectangle.stack.fill",
                              accessibilityDescription: "MuseDock")?
                .withSymbolConfiguration(cfg)
            img?.isTemplate = true
            button.image = img
            button.toolTip = "MuseDock — 點一下切換帳號"
        }
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        statusItem = item
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu == statusItem?.menu else { return }
        rebuildStatusMenu(menu)
    }

    func rebuildStatusMenu(_ menu: NSMenu) {
        menu.removeAllItems()

        let head = NSMenuItem(title: accounts.indices.contains(current)
                                ? "MuseDock · \(accounts[current].name)" : "MuseDock",
                              action: nil, keyEquivalent: "")
        head.isEnabled = false
        menu.addItem(head)
        menu.addItem(.separator())

        let dups = duplicateMap()
        for idx in visualOrder {
            let acc = accounts[idx]
            let dup = dups[idx]
            var title = "\(acc.name)　⌘\(acc.slot)"
            if let d = dup { title += "　⚠︎ 疑似同 \(accounts[d].slot) 號" }
            let it = NSMenuItem(title: title, action: #selector(statusPick(_:)), keyEquivalent: "")
            it.target = self
            it.tag = idx
            it.state = idx == current ? .on : .off
            let state = loginStates[acc.storeID] ?? "unknown"
            it.image = statusDot(state: state)
            var tips: [String] = []
            if !acc.profileDir.isEmpty { tips.append("Chrome \(acc.profileDir)") }
            if acc.email.contains("@") { tips.append(acc.email) }
            tips.append(loginIndicatorText(state, lastKnown: acc.loggedIn))
            if let d = dup {
                tips.append("疑似與 \(accounts[d].slot) 號重複；請自行確認")
            }
            it.toolTip = tips.joined(separator: " · ")
            menu.addItem(it)
        }

        menu.addItem(.separator())
        let toggle = NSMenuItem(title: window.isVisible ? "隱藏視窗" : "顯示視窗",
                                action: #selector(toggleWindow), keyEquivalent: "")
        toggle.target = self
        menu.addItem(toggle)

        let reload = NSMenuItem(title: "重新載入", action: #selector(reloadPage), keyEquivalent: "")
        reload.target = self
        menu.addItem(reload)

        let chrome = NSMenuItem(title: "從 Chrome 匯入", action: nil, keyEquivalent: "")
        chrome.submenu = chromeSubmenu()
        menu.addItem(chrome)

        let add = NSMenuItem(title: "新增帳號…", action: #selector(addAccount), keyEquivalent: "")
        add.target = self
        menu.addItem(add)

        menu.addItem(.separator())
        let auto = NSMenuItem(title: launchAtLoginTitle, action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        auto.target = self
        auto.state = launchAtLogin ? .on : .off
        menu.addItem(auto)
        menu.addItem(.separator())
        menu.addItem(withTitle: "結束 MuseDock", action: #selector(NSApplication.terminate(_:)),
                     keyEquivalent: "q")
    }

    private func statusDot(state: String) -> NSImage {
        let d: CGFloat = 9
        let img = NSImage(size: NSSize(width: d, height: d))
        img.lockFocus()
        loginIndicatorColor(state).setFill()
        NSBezierPath(ovalIn: NSRect(x: 0.5, y: 0.5, width: d - 1, height: d - 1)).fill()
        img.unlockFocus()
        return img
    }

    @objc func showWindow() {
        activateAppRetry()
        window.makeKeyAndOrderFront(nil)
        // 視窗重新可見時補一次探測（隱藏時 Next.js 不 hydrate，量不準）
        restoreCurrentIfNeeded()
        scheduleLoginProbe(for: current, force: true)
    }

    func restoreCurrentIfNeeded() {
        hiddenSince = nil
        if accounts.indices.contains(current), webViews[accounts[current].storeID] == nil { select(current) }
    }

    func windowDidBecomeKey(_ notification: Notification) { restoreCurrentIfNeeded(); scheduleLoginProbe(for: current, force: true) }
    func windowDidDeminiaturize(_ notification: Notification) { restoreCurrentIfNeeded() }
    func windowWillClose(_ notification: Notification) { hiddenSince = Date() }

    // MARK: 開機自動啟動

    var launchAtLogin: Bool { SMAppService.mainApp.status == .enabled }

    /// 選單文字（需要系統批准時多給一句提示）
    var launchAtLoginTitle: String {
        switch SMAppService.mainApp.status {
        case .requiresApproval: return "開機時自動啟動（需在系統設定允許）"
        default: return "開機時自動啟動"
        }
    }

    @objc func toggleLaunchAtLogin() {
        let svc = SMAppService.mainApp
        do {
            if svc.status == .enabled {
                try svc.unregister()
                statusLabel.stringValue = "已關閉開機自動啟動"
                emit("AUTOSTART off status=\(svc.status.rawValue)")
            } else {
                try svc.register()
                statusLabel.stringValue = svc.status == .requiresApproval
                    ? "請到「系統設定 › 一般 › 登入項目」允許 MuseDock"
                    : "已設定開機自動啟動"
                emit("AUTOSTART on status=\(svc.status.rawValue)")
            }
        } catch {
            emit("AUTOSTART err \(error.localizedDescription) status=\(svc.status.rawValue)")
            let a = NSAlert()
            a.alertStyle = .warning
            a.messageText = "無法設定開機自動啟動"
            a.informativeText = "\(error.localizedDescription)\n\n請確認 MuseDock 位於「應用程式」資料夾；若系統要求，請到「系統設定 › 一般 › 登入項目」允許。"
            a.addButton(withTitle: "好")
            a.runModal()
        }
        buildMenu()
    }

    /// 命令列自測：MUSE_AUTOSTART=status|on|off
    func autostartCLI(_ cmd: String) {
        let svc = SMAppService.mainApp
        switch cmd {
        case "on":
            do { try svc.register() } catch { emit("AUTOSTART_ERR \(error.localizedDescription)") }
        case "off":
            do { try svc.unregister() } catch { emit("AUTOSTART_ERR \(error.localizedDescription)") }
        default:
            break
        }
        let state: String
        switch svc.status {
        case .enabled: state = "enabled"
        case .requiresApproval: state = "requiresApproval"
        case .notRegistered: state = "notRegistered"
        case .notFound: state = "notFound"
        @unknown default: state = "unknown(\(svc.status.rawValue))"
        }
        emit("AUTOSTART cmd=\(cmd) status=\(state)")
    }

    @objc func toggleWindow() {
        if window.isVisible {
            window.orderOut(nil)
        } else {
            showWindow()
        }
    }

    @objc func statusPick(_ sender: NSMenuItem) {
        showWindow()
        select(sender.tag)
    }

    /// 「從 Chrome 匯入」子選單（側邊欄與選單列共用）
    func chromeSubmenu() -> NSMenu {
        let sub = NSMenu()
        chromeProfiles = ChromeCookies.profiles()
        if chromeProfiles.isEmpty {
            let none = NSMenuItem(title: "找不到 Chrome Profile", action: nil, keyEquivalent: "")
            none.isEnabled = false
            sub.addItem(none)
            return sub
        }
        for (i, p) in chromeProfiles.enumerated() {
            let title = p.cookieCount <= 0
                ? "\(p.name) — \(p.dir)（無 muse cookie）"
                : "\(p.name) — \(p.dir) · \(p.cookieCount) 筆"
            let it = NSMenuItem(title: title, action: #selector(importChromeProfile(_:)), keyEquivalent: "")
            it.target = self
            it.tag = i
            it.isEnabled = p.cookieCount > 0 && !accounts.isEmpty
            it.toolTip = (p.email.isEmpty ? "" : p.email + " · ") + "上次使用 \(p.lastUsedText)"
            if accounts.indices.contains(current),
               ChromeCookies.profile(matching: accounts[current].name, in: chromeProfiles)?.dir == p.dir {
                it.state = .on
            }
            sub.addItem(it)
        }
        sub.addItem(.separator())
        let refresh = NSMenuItem(title: "重新掃描", action: #selector(refreshChromeList), keyEquivalent: "")
        refresh.target = self
        sub.addItem(refresh)
        return sub
    }

    @objc func showMoreMenu(_ sender: NSButton) {
        let m = NSMenu()

        // 直接從 Chrome Profile 匯入（不必先手動匯出 cookies.txt）
        let chromeItem = NSMenuItem(title: "從 Chrome 匯入", action: nil, keyEquivalent: "")
        chromeItem.submenu = chromeSubmenu()
        m.addItem(chromeItem)

        let importItem = NSMenuItem(title: "從 cookies.txt 匯入…", action: #selector(importCookies), keyEquivalent: "")
        importItem.target = self
        m.addItem(importItem)
        let rename = NSMenuItem(title: "重新命名…", action: #selector(renameAccount), keyEquivalent: "")
        rename.target = self
        m.addItem(rename)
        if !accounts.isEmpty {
            let target = accounts[current].group == Account.mainGroup ? Account.backupGroup : Account.mainGroup
            let move = NSMenuItem(title: "移至「\(target)」", action: #selector(moveGroup), keyEquivalent: "")
            move.target = self
            m.addItem(move)
        }
        m.addItem(.separator())
        let wipe = NSMenuItem(title: "清除此帳號資料", action: #selector(wipe), keyEquivalent: "")
        wipe.target = self
        m.addItem(wipe)
        m.addItem(.separator())
        let del = NSMenuItem(title: "刪除帳號…", action: #selector(deleteAccount), keyEquivalent: "")
        del.target = self
        m.addItem(del)
        let b = sender
        m.popUp(positioning: nil, at: NSPoint(x: 0, y: b.bounds.height + 4), in: b)
    }

    // MARK: 動作

    /// 選單切帳號的 action：直接切。
    /// 不再做「輸入框放行」——Chrome 式 ⌘n 無視輸入框焦點照樣切；
    /// 而且 Muse 的 composer 永遠聚焦，放行會讓切換完全失效。
    @objc func switchTo(_ sender: NSMenuItem) {
        select(sender.tag)
    }
    @objc func reloadPage() {
        guard accounts.indices.contains(current) else { return }
        if let w = webViews[accounts[current].storeID] { w.reload() }
        else { select(current) }
    }

    @objc func setMemoryMode(_ sender: NSMenuItem) {
        UserDefaults.standard.set(sender.tag, forKey: "idleReleaseSeconds")
        startIdleTimer()
        releaseIdleWebViews()
        buildMenu()
    }

    @objc func showResourceUsage() {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        let rss = result == KERN_SUCCESS ? "\(info.resident_size / 1048576) MiB" : "無法取得"
        let alert = NSAlert()
        alert.messageText = "MuseDock 資源使用"
        alert.informativeText = "主程序記憶體：\(rss)\n載入中的帳號網頁：\(webViews.count) / \(accounts.count)\n不含 WebKit 子程序；完整記憶體請以活動監視器為準。"
        alert.runModal()
    }

    @objc func openInBrowser() {
        guard !accounts.isEmpty else { return }
        NSWorkspace.shared.open(url)
    }

    @objc func addAccount() {
        let alert = NSAlert()
        alert.messageText = "新增 Muse 帳號"
        alert.informativeText = "建立後會開啟獨立隔離空間，請在 Muse 網頁正常登入。"
        alert.addButton(withTitle: "建立")
        alert.addButton(withTitle: "取消")
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 60))
        let field = NSTextField(frame: NSRect(x: 0, y: 34, width: 260, height: 24))
        field.placeholderString = "帳號名稱"
        field.stringValue = "帳號 \(accounts.count + 1)"
        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 140, height: 24), pullsDown: false)
        popup.addItems(withTitles: [Account.mainGroup, Account.backupGroup])
        popup.selectItem(at: 1)
        box.addSubview(field)
        box.addSubview(popup)
        alert.accessoryView = box
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let name = field.stringValue.isEmpty ? "帳號 \(accounts.count + 1)" : field.stringValue
        let group = popup.indexOfSelectedItem == 0 ? Account.mainGroup : Account.backupGroup
        let nextSlot = (accounts.map(\.slot).max() ?? 0) + 1
        accounts.append(Account(name: name, email: "未登入", storeID: UUID().uuidString,
                                group: group, slot: nextSlot))
        Store.save(accounts)
        rebuildCards()
        buildMenu()
        select(accounts.count - 1)
    }

    @objc func renameAccount() {
        guard !accounts.isEmpty else { return }
        let alert = NSAlert()
        alert.messageText = "重新命名"
        alert.addButton(withTitle: "儲存")
        alert.addButton(withTitle: "取消")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = accounts[current].name
        alert.accessoryView = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        accounts[current].name = field.stringValue
        Store.save(accounts)
        rebuildCards()
        buildMenu()
        select(current)
    }

    @objc func deleteAccount() {
        guard !accounts.isEmpty else { return }
        let acc = accounts[current]
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "刪除「\(acc.name)」？"
        alert.informativeText = "會一併清除它的登入態與網站資料（該帳號的獨立儲存空間），無法復原。編號 \(acc.slot) 不會被後面的帳號重用。"
        alert.addButton(withTitle: "刪除")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        performDelete(at: current)
    }

    /// 真正執行刪除（含清空 WebKit 資料目錄）。UI 與自測入口共用同一份。
    func performDelete(at index: Int, onPurged: ((_ removed: Bool, _ detail: String) -> Void)? = nil) {
        guard !Store.frozen, accounts.indices.contains(index) else { return }
        let acc = accounts[index]

        webViews[acc.storeID]?.stopLoading()
        webViews[acc.storeID]?.removeFromSuperview()
        webViews[acc.storeID] = nil
        AvatarStore.remove(for: acc.storeID)      // 頭像快取跟著帳號一起走
        avatarBusy.remove(acc.storeID)

        // 先讓 WebKit 清 cookie/localStorage，再把它沒清掉的快取目錄整個刪掉
        let beforeSize = Store.websiteDataSize(for: acc.storeID)
        var purged = false
        func purge() {
            guard !purged else { return }
            purged = true
            Store.purgeWebsiteDataDir(for: acc.storeID) { [weak self] removed, detail in
                let freed = beforeSize.map { "，釋放 \($0)" } ?? ""
                self?.statusLabel.stringValue = removed
                    ? "已刪除 \(acc.name)（編號 ⇧\(acc.slot) 保留不重用）\(freed)"
                    : "已刪除 \(acc.name)，但資料目錄殘留（\(detail)）"
                emit("PURGE slot=\(acc.slot) store=\(acc.storeID) removed=\(removed) \(detail)")
                onPurged?(removed, detail)
            }
        }
        if let id = UUID(uuidString: acc.storeID) {
            WKWebsiteDataStore(forIdentifier: id)
                .removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(),
                            modifiedSince: .distantPast) { purge() }
            // removeData 遲遲沒回呼也不卡住清理
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) { purge() }
        } else {
            purge()
        }

        accounts.remove(at: index)
        Store.save(accounts)
        rebuildCards()
        buildMenu()
        if accounts.isEmpty {
            current = 0
            showEmptyState()
        } else {
            if index < current { current -= 1 }
            current = min(current, accounts.count - 1)
            select(current)
        }
        statusLabel.stringValue = "已刪除 \(acc.name)，正在清除網站資料…"
    }

    @objc func moveGroup() {
        guard !accounts.isEmpty else { return }
        let target = accounts[current].group == Account.mainGroup ? Account.backupGroup : Account.mainGroup
        accounts[current].group = target
        Store.save(accounts)
        rebuildCards()
        buildMenu()
        select(current)
        statusLabel.stringValue = "\(accounts[current].name) → \(target)"
    }

    @objc func wipe() {
        guard !accounts.isEmpty else { return }
        wipeAccount(at: current)
    }

    /// 清除某個帳號的網站資料（保留帳號），同樣補刀刪掉 WebKit 留下的快取目錄。
    /// 與 `performDelete` 的差別：這裡帳號還在，所以清完會重建一個乾淨的 WebView。
    func wipeAccount(at index: Int, done: ((_ removed: Bool, _ detail: String) -> Void)? = nil) {
        guard !Store.frozen, accounts.indices.contains(index) else { done?(false, "invalid index or frozen store"); return }
        let acc = accounts[index]
        let storeID = acc.storeID
        guard let uuid = UUID(uuidString: storeID) else {
            done?(false, "invalid storeID"); return
        }
        let beforeSize = Store.websiteDataSize(for: storeID)
        WKWebsiteDataStore(forIdentifier: uuid)
            .removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(),
                        modifiedSince: .distantPast) { [weak self] in
                guard let self else { return }
                self.webViews[storeID]?.stopLoading()
                self.webViews[storeID]?.removeFromSuperview()
                self.webViews[storeID] = nil
                // 清掉網站資料等於換一個身分，舊頭像不該留著
                AvatarStore.remove(for: storeID)
                self.avatarBusy.remove(storeID)
                self.avatarAt.removeValue(forKey: storeID)
                if let idx = self.accounts.firstIndex(where: { $0.storeID == storeID }) { self.accounts[idx].loggedIn = false }
                Store.save(self.accounts)
                self.rebuildCards()
                self.statusLabel.stringValue = "已清除 \(acc.name) 的網站資料，正在清快取目錄…"

                Store.purgeWebsiteDataDir(for: storeID) { [weak self] removed, detail in
                    guard let self else { return }
                    let freed = beforeSize.map { "，釋放 \($0)" } ?? ""
                    self.statusLabel.stringValue = removed
                        ? "已清除 \(acc.name) 的所有網站資料（含快取目錄）\(freed)"
                        : "已清除 \(acc.name) 的資料，但目錄殘留（\(detail)）"
                    emit("WIPE slot=\(acc.slot) store=\(storeID) removedDir=\(removed) \(detail)")
                    // 重建乾淨的 WebView（會讓 WebKit 重新建立一個空目錄）
                    if self.webViews[storeID] == nil, let idx = self.accounts.firstIndex(where: { $0.storeID == storeID }), idx == self.current {
                        self.select(idx)
                    }
                    done?(removed, detail)
                }
            }
    }

    // MARK: 匯入

    /// 把 cookie 寫進某個帳號的隔離存儲，並重新載入頁面
    func install(cookies: [HTTPCookie], into idx: Int, source: String,
                 email: String = "", profileDir: String = "") {
        guard accounts.indices.contains(idx) else { return }
        let acc = accounts[idx]
        guard let uuid = UUID(uuidString: acc.storeID) else { return }
        let store = WKWebsiteDataStore(forIdentifier: uuid)
        let group = DispatchGroup()
        for c in cookies { group.enter(); store.httpCookieStore.setCookie(c) { group.leave() } }
        group.notify(queue: .main) { [weak self] in
            guard let self, let idx = self.accounts.firstIndex(where: { $0.storeID == acc.storeID }) else { return }
            self.accounts[idx].loggedIn = false
            if email.contains("@") { self.accounts[idx].email = email }
            if !profileDir.isEmpty { self.accounts[idx].profileDir = profileDir }
            Store.save(self.accounts)
            self.rebuildCards()
            self.select(idx)
            self.statusLabel.stringValue = "已從\(source)匯入 \(cookies.count) 筆 cookie 到 \(acc.name)"
            self.webViews[acc.storeID]?.load(URLRequest(url: self.url))
        }
    }

    @objc func refreshChromeList() {
        chromeProfiles = ChromeCookies.profiles()
        let n = chromeProfiles.filter { $0.cookieCount > 0 }.count
        statusLabel.stringValue = "掃描到 \(chromeProfiles.count) 個 Chrome Profile，其中 \(n) 個有 muse cookie"
    }

    /// 用 Chrome Profile 補齊帳號的來源資訊（Profile 目錄 + email），只補空的
    func syncChromeIdentity() {
        guard ChromeCookies.isInstalled else { return }
        let list = ChromeCookies.profiles()
        var changed = false
        for i in accounts.indices {
            guard let p = ChromeCookies.profile(matching: accounts[i].name, in: list) else { continue }
            if accounts[i].profileDir.isEmpty {
                accounts[i].profileDir = p.dir
                changed = true
            }
            if !accounts[i].email.contains("@"), p.email.contains("@") {
                accounts[i].email = p.email
                changed = true
            }
        }
        if changed { Store.save(accounts) }
    }

    /// 依編號清除網站資料（保留帳號），供自測使用。走的是 UI 的同一條路徑。
    func wipeBySlot(slot: Int) {
        guard let idx = accounts.firstIndex(where: { $0.slot == slot }) else {
            emit("ERR_NO_SLOT \(slot)"); exit(3)
        }
        let name = accounts[idx].name
        let storeID = accounts[idx].storeID
        let before = Store.websiteDataSize(for: storeID) ?? "none"
        emit("WIPING slot=\(slot) name=\(name) dir_before=\(before)")
        wipeAccount(at: idx) { removed, detail in
            emit("WIPE_DIR removed=\(removed) \(detail) (before \(before))")
            let after = Store.websiteDataSize(for: storeID) ?? "none"
            emit("DIR_AFTER \(after)")
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { exit(0) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { emit("WIPE timeout"); exit(0) }
    }

    /// 依編號移除帳號並清空其隔離存儲（供自測／維護使用）。走的是 UI 刪除的同一條路徑。
    func dropAccount(slot: Int) {
        guard let idx = accounts.firstIndex(where: { $0.slot == slot }) else {
            emit("ERR_NO_SLOT \(slot)"); exit(3)
        }
        let name = accounts[idx].name
        let storeID = accounts[idx].storeID
        let before = Store.websiteDataSize(for: storeID) ?? "none"
        emit("DROPPING slot=\(slot) name=\(name) dir_before=\(before)")
        performDelete(at: idx) { removed, detail in
            emit("PURGE_DIR removed=\(removed) \(detail) (before \(before))")
            exit(0)
        }
        emit("DROPPED slot=\(slot) name=\(name) remain=\(accounts.count)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) {
            emit("DROP timeout"); exit(0)
        }
    }

    /// 診斷用：載入指定編號帳號並輸出頁面上的帳號資訊
    func probeWho(slot: Int) {
        guard let idx = accounts.firstIndex(where: { $0.slot == slot }) else {
            emit("ERR_SLOT \(slot)"); exit(3)
        }
        emit("WHO_START slot=\(slot) name=\(accounts[idx].name)")
        select(idx)
    }

    /// 命令列自測用：把頁面上所有可能是頭像的資源倒出來（img / 背景圖 / avatar 容器）
    func probeAvatar(slot: Int) {
        guard let idx = accounts.firstIndex(where: { $0.slot == slot }) else {
            emit("ERR_SLOT \(slot)"); exit(3)
        }
        emit("AVATAR_START slot=\(slot) name=\(accounts[idx].name) store=\(accounts[idx].storeID)")
        select(idx)
        DispatchQueue.main.asyncAfter(deadline: .now() + 45) {
            emit("AVATAR_TIMEOUT")
            exit(6)
        }
    }

    /// 命令列自測用：直接從某個 Chrome Profile 匯入到同名帳號
    func applyChromeImport(dir: String) {
        chromeProfiles = ChromeCookies.profiles()
        guard let p = chromeProfiles.first(where: { $0.dir == dir }) else {
            emit("ERR_NO_PROFILE \(dir)"); exit(3)
        }
        guard !accounts.isEmpty else { emit("ERR_NO_ACCOUNT"); exit(4) }
        let idx = accounts.firstIndex { $0.name == p.name }
            ?? accounts.firstIndex { $0.name.lowercased() == p.name.lowercased() } ?? current
        let owner = accounts.firstIndex { !$0.profileDir.isEmpty && $0.profileDir == dir }
        emit("CHROME_APPLY dir=\(dir) profile=\(p.name) target=\(accounts[idx].name) already=\(owner.map { String(accounts[$0].slot) } ?? "-")")
        do {
            let cookies = try ChromeCookies.cookies(for: dir)
            emit("CHROME_APPLY cookies=\(cookies.count)")
            install(cookies: cookies, into: idx, source: " \(dir) ", email: p.email, profileDir: dir)
        } catch {
            emit("CHROME_APPLY_ERR \(error.localizedDescription)")
            exit(9)
        }
    }

    /// 同一個 Chrome Profile 來源目錄只該對應一個帳號。
    /// 指紋（`duplicateMap`）要等頁面載完才比得出來，但 `profileDir` 匯入當下就有，
    /// 拿它做預檢幾乎零成本，能擋掉絕大多數「同一個 Profile 匯入兩次」。
    func ownerOf(profileDir dir: String) -> Int? {
        guard !dir.isEmpty else { return nil }
        return accounts.firstIndex { !$0.profileDir.isEmpty && $0.profileDir == dir }
    }

    /// 匯入前預檢的文案（純函式，UI 只負責顯示；命令列自測才能斷言「該不該問、問什麼」）
    func reimportPrompt(profile p: ChromeProfile, owner: Int, target: Int)
        -> (title: String, body: String, confirm: String) {
        if owner == target {
            return ("「\(p.name)」已經匯入過",
                    "來源目錄 \(p.dir) 上次匯入到「\(accounts[owner].name)」（⇧\(accounts[owner].slot)）。\n"
                    + "繼續會用 Chrome 目前的 cookie 覆蓋這個帳號的登入狀態。",
                    "重新匯入")
        }
        return ("這個 Profile 已經匯入過了",
                "\(p.dir) 對應的是「\(accounts[owner].name)」（⇧\(accounts[owner].slot)）。\n\n"
                + "匯入到「\(accounts[target].name)」會多出一張同一個帳號的卡片；"
                + "重複偵測要等頁面載完才比得出來，所以在寫入前先攔一次。",
                "仍要新增")
    }

    /// 匯入前預檢：這個來源目錄已經有主人了嗎？有就先問再寫。
    /// 回傳 false = 使用者取消。
    func confirmReimport(profile p: ChromeProfile, owner: Int, target: Int) -> Bool {
        let text = reimportPrompt(profile: p, owner: owner, target: target)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = text.title
        alert.informativeText = text.body
        alert.addButton(withTitle: text.confirm)
        alert.addButton(withTitle: "取消")
        return alert.runModal() == .alertFirstButtonReturn
    }

    @objc func importChromeProfile(_ sender: NSMenuItem) {
        guard chromeProfiles.indices.contains(sender.tag), !accounts.isEmpty else { return }
        let p = chromeProfiles[sender.tag]

        // ── 預檢放最前面：在任何寫入（含「建立新帳號」的 append）之前 ──
        // 若先解析 target、甚至在「建立新帳號」分支 append 完才預檢，
        // 新帳號的 profileDir 已經寫成 p.dir，ownerOf 會把它當成「已有主人」，
        // 使用者剛選完「建立新帳號」又立刻被問「這個 Profile 已經匯入過」。
        if let owner = ownerOf(profileDir: p.dir) {
            // 目標還沒定：先看是不是同名帳號（owner 之外的同名也算）
            let sameName = accounts.firstIndex { $0.name.lowercased() == p.name.lowercased() }
            let target = sameName ?? owner
            emit("CHROME_PRECHECK dir=\(p.dir) already=\(accounts[owner].slot) target=\(accounts[target].slot)")
            if !confirmReimport(profile: p, owner: owner, target: target) {
                statusLabel.stringValue = "已取消匯入"
                emit("CHROME_PRECHECK cancelled dir=\(p.dir)")
                return
            }
        }

        // 同名帳號就直接匯進去，否則問一下
        var target = accounts.firstIndex { $0.name == p.name }
            ?? accounts.firstIndex { $0.name.lowercased() == p.name.lowercased() }
        if target == nil {
            let alert = NSAlert()
            alert.messageText = "要匯入到哪個帳號？"
            alert.informativeText = "\(p.dir)（\(p.name)）有 \(p.cookieCount) 筆 muse.ai cookie。"
            alert.addButton(withTitle: "匯入到「\(accounts[current].name)」")
            alert.addButton(withTitle: "建立新帳號「\(p.name)」")
            alert.addButton(withTitle: "取消")
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                target = current
            case .alertSecondButtonReturn:
                let slot = (accounts.map(\.slot).max() ?? 0) + 1
                accounts.append(Account(name: p.name, email: p.email.isEmpty ? "未登入" : p.email,
                                        storeID: UUID().uuidString,
                                        group: Account.backupGroup, slot: slot,
                                        profileDir: p.dir))
                Store.save(accounts)
                target = accounts.count - 1
            default:
                return
            }
        }
        guard let idx = target else { return }

        statusLabel.stringValue = "正在解密 \(p.dir) 的 cookie…"
        let dir = p.dir
        guard accounts.indices.contains(idx) else { return }
        let targetID = accounts[idx].storeID
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let cookies = try ChromeCookies.cookies(for: dir)
                DispatchQueue.main.async { [weak self] in
                    guard let self, let idx = self.accounts.firstIndex(where: { $0.storeID == targetID }) else { return }
                    self.rebuildCards()
                    self.install(cookies: cookies, into: idx, source: " \(dir) ", email: p.email, profileDir: dir)
                    self.buildMenu()
                }
            } catch {
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.statusLabel.stringValue = "匯入失敗：\(error.localizedDescription)"
                    let a = NSAlert()
                    a.alertStyle = .warning
                    a.messageText = "匯入失敗"
                    a.informativeText = error.localizedDescription
                    a.runModal()
                }
            }
        }
    }

    @objc func importCookies() {
        guard !accounts.isEmpty else { return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = "選擇 cookies.txt（Netscape 格式）"
        guard panel.runModal() == .OK, let f = panel.url else { return }
        guard let text = try? String(contentsOf: f, encoding: .utf8) else {
            statusLabel.stringValue = "讀不到檔案"; return
        }
        let cookies = CookieParser.parse(netscape: text)
        guard !cookies.isEmpty else {
            statusLabel.stringValue = "檔案裡沒有可用 cookie"; return
        }
        install(cookies: cookies, into: current, source: "檔案")
    }

    // MARK: 命令列匯入測試（MUSE_IMPORT_FILE / MUSE_IMPORT_ACCOUNT）

    func runImport(account key: String, file: String) {
        guard let idx = accounts.firstIndex(where: { String($0.slot) == key || $0.name == key }) else {
            emit("ERR_NO_ACCOUNT key=\(key)")
            exit(3)
        }
        guard let text = try? String(contentsOfFile: file, encoding: .utf8) else {
            emit("ERR_READ_FILE \(file)")
            exit(4)
        }
        let cookies = CookieParser.parse(netscape: text)
        let acc = accounts[idx]
        emit("IMPORT account=\(acc.name) slot=\(acc.slot) parsed=\(cookies.count)")
        guard !cookies.isEmpty else { exit(5) }

        let store = WKWebsiteDataStore(forIdentifier: UUID(uuidString: acc.storeID)!)
        let g = DispatchGroup()
        for c in cookies { g.enter(); store.httpCookieStore.setCookie(c) { g.leave() } }
        g.notify(queue: .main) {
            store.httpCookieStore.getAllCookies { list in
                let muse = list.filter { $0.domain.contains("muse") }
                emit("STORE total=\(list.count) muse=\(muse.count) sess=\(muse.contains { $0.name == "hatch_sess" })")
                if idx < self.accounts.count {
                    self.accounts[idx].loggedIn = true
                    Store.save(self.accounts)
                }
                self.select(idx)
                self.webView(for: idx).load(URLRequest(url: URL(string: "https://muse.ai")!))
                DispatchQueue.main.asyncAfter(deadline: .now() + 40) {
                    emit("RESULT timeout")
                    exit(6)
                }
            }
        }
    }

    // MARK: 生命週期

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// run loop 真正跑起來後才呼叫，這是 macOS 14 上唯一可靠的激活時機。
    /// init 階段（`app.run()` 之前）呼叫 activate 常被系統忽略，導致 App 一直
    /// `active=false`、本地監視器收不到 ⌘n、熱鍵完全失效。
    func applicationDidFinishLaunching(_ notification: Notification) {
        if RESOURCE_SELFTEST { return }
        activateAppRetry()
        // 全域熱鍵的回呼：先查 DOM 焦點（輸入框內放行），再切帳號
        globalHotKeys.onPress = { [weak self] n in
            self?.selectBySlot(n)
        }
        // 全域熱鍵「始終註冊」：回呼裡會再檢查 NSApp.isActive，只有前台才切。
        // macOS 14 上 App 自激活不可靠（active/resign 反覆橫跳），若改成「active 時
        // 註冊、resign 時註銷」，熱鍵會跟著一起失效。始終註冊 + 回呼判斷 active 最穩。
        if NSApp.isActive { globalHotKeys.register(slots: accounts.map(\.slot)) }
    }

    /// 診斷：App 成為 active（key app）時記一筆，方便追蹤激活狀態。
    func applicationDidBecomeActive(_ notification: Notification) {
        if !RESOURCE_SELFTEST { globalHotKeys.register(slots: accounts.map(\.slot)) }
        emit("APP_ACTIVE keyWindow=\(window.isKeyWindow) canBecomeKey=\(window.canBecomeKey)")
    }

    func applicationWillResignActive(_ notification: Notification) {
        globalHotKeys.unregister()
        emit("APP_RESIGN")
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWindow()
        return true
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard let idx = accounts.firstIndex(where: { webViews[$0.storeID] === webView }) else { return }
        let id = accounts[idx].storeID
        let wasCurrent = idx == current && window.isVisible && !window.isMiniaturized
        let recent = recoveryAt[id].map { Date().timeIntervalSince($0) < 60 } ?? false
        releaseWebView(storeID: id, reason: "web-process-terminated")
        if wasCurrent && !recent {
            recoveryAt[id] = Date()
            select(idx)
            statusLabel.stringValue = "網頁程序已重新載入，請檢查未送出的內容"
        } else if wasCurrent {
            statusLabel.stringValue = "網頁程序再次中斷，請按 ⌘R 重載"
        }
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        guard let idx = accounts.firstIndex(where: { webViews[$0.storeID] === webView }) else { return }
        let id = accounts[idx].storeID
        cancelLoginProbe(id)
        fpTokens.removeValue(forKey: id); fpBusy.remove(id); fpAt.removeValue(forKey: id)
        loginStates[id] = "unknown"
        rebuildCards()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if isMuseHost(webView.url?.host),
           let idx = accounts.firstIndex(where: { webViews[$0.storeID] === webView }) {
            scheduleFingeremit(for: idx)
            scheduleLoginProbe(for: idx, force: true)
            scheduleAvatarCapture(for: idx)
            scheduleComposerFocus(for: idx)   // 頁面載完才有 composer，這裡再試一次
        }
        if AVATAR_SLOT != nil && !avatarFired && isMuseHost(webView.url?.host) {
            avatarFired = true
            let wait = Double(ProcessInfo.processInfo.environment["MUSE_PROBE_WAIT"] ?? "12") ?? 12
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) {
                let js = """
                return await (async () => {
                  const box = (el) => { const r = el.getBoundingClientRect();
                    return { w: Math.round(r.width), h: Math.round(r.height) }; };
                  const out = { href: location.href, imgCount: 0, imgs: [], bgs: [], cands: [],
                                hatch: [], canvases: 0, blobs: [] };
                  const chain = (el) => {
                    const p = [];
                    let n = el.parentElement, i = 0;
                    while (n && i < 4) {
                      const ds = [...n.attributes].filter(a => a.name.startsWith('data-'))
                        .map(a => a.name + '=' + String(a.value).slice(0, 24)).join(' ');
                      p.push(n.tagName + '.' + String(n.className || '').split(' ').slice(0, 3).join('.') +
                             (ds ? ' {' + ds + '}' : ''));
                      n = n.parentElement; i++;
                    }
                    return p;
                  };
                  out.canvases = document.querySelectorAll('canvas').length;
                  const hatchEls = document.querySelectorAll('[data-hatch-avatar-interaction], [aria-label="Muse"]');
                  for (const el of [...hatchEls].slice(0, 3)) {
                    const b = box(el);
                    out.hatch.push({ w: b.w, h: b.h,
                      attrs: [...el.attributes].map(a => a.name + '=' + String(a.value).slice(0, 40)),
                      html: el.outerHTML.replace(/\\s+/g, ' ').slice(0, 700) });
                  }
                  const imgs = [...document.querySelectorAll('img')];
                  out.imgCount = imgs.length;
                  for (const i of imgs.slice(0, 40)) {
                    const b = box(i);
                    out.imgs.push({ src: String(i.currentSrc || i.src || '').slice(0, 200),
                                    cls: String(i.className || '').slice(0, 60),
                                    alt: String(i.alt || '').slice(0, 30),
                                    w: b.w, h: b.h, nw: i.naturalWidth, nh: i.naturalHeight,
                                    vis: i.offsetParent !== null, chain: chain(i) });
                  }
                  // 把前 3 張 blob 圖轉成 dataURL，看看實際畫的是什麼
                  for (const i of imgs.slice(0, 3)) {
                    try {
                      const s = i.currentSrc || i.src;
                      if (!s.startsWith('blob:')) continue;
                      const blob = await (await fetch(s)).blob();
                      const dataUrl = await new Promise(res => {
                        const fr = new FileReader();
                        fr.onload = () => res(String(fr.result));
                        fr.readAsDataURL(blob);
                      });
                      out.blobs.push({ type: blob.type, size: blob.size,
                                       head: dataUrl.slice(0, 80), full: dataUrl });
                    } catch (e) { out.blobs.push({ err: String(e) }); }
                  }
                  out.videos = [];
                  for (const v of document.querySelectorAll('video')) {
                    const r = v.getBoundingClientRect();
                    const info = { src: String(v.currentSrc || v.src || '').slice(0, 60),
                                   w: Math.round(r.width), h: Math.round(r.height),
                                   vw: v.videoWidth, vh: v.videoHeight, rs: v.readyState };
                    try {
                      const c = document.createElement('canvas');
                      c.width = v.videoWidth || 128;
                      c.height = v.videoHeight || 128;
                      c.getContext('2d').drawImage(v, 0, 0, c.width, c.height);
                      info.frame = c.toDataURL('image/png');
                    } catch (e) { info.err = String(e); }
                    out.videos.push(info);
                    if (out.videos.length >= 4) break;
                  }
                  if (typeof clickSel === 'string' && clickSel.length > 0) {
                    const target = document.querySelector(clickSel);
                    out.clicked = !!target;
                    if (target) {
                      target.click();
                      await new Promise(r => setTimeout(r, 1600));
                      out.after = {
                        imgCount: document.querySelectorAll('img').length,
                        imgs: [...document.querySelectorAll('img')]
                                .map(i => String(i.currentSrc || i.src || '').slice(0, 200)).slice(0, 10),
                        text: (document.body ? document.body.innerText : '')
                                .replace(/\\s+/g, ' ').slice(-800)
                      };
                    }
                  }
                  const seen = new Set();
                  for (const el of document.querySelectorAll('body *')) {
                    if (el.children.length > 2) continue;
                    const bg = getComputedStyle(el).backgroundImage;
                    if (!bg || bg === 'none' || bg.indexOf('url(') < 0 || seen.has(bg)) continue;
                    seen.add(bg);
                    const b = box(el);
                    if (b.w < 16 || b.h < 16) continue;
                    out.bgs.push({ bg: bg.slice(0, 200), tag: el.tagName,
                                   cls: String(el.className || '').slice(0, 60), w: b.w, h: b.h });
                  }
                  const sel = '[class*=avatar],[class*=Avatar],[data-testid*=avatar],[class*=profile],[class*=account],[aria-label*=ccount]';
                  for (const el of document.querySelectorAll(sel)) {
                    const b = box(el);
                    if (b.w < 8 || b.h < 8 || b.w > 600) continue;
                    out.cands.push({ tag: el.tagName, cls: String(el.className || '').slice(0, 70),
                                     w: b.w, h: b.h,
                                     html: el.innerHTML.replace(/\\s+/g, ' ').slice(0, 180) });
                    if (out.cands.length >= 24) break;
                  }
                  return JSON.stringify(out);
                })();
                """
                let sel = ProcessInfo.processInfo.environment["MUSE_AVATAR_CLICK"] ?? ""
                webView.callAsyncJavaScript(js, arguments: ["clickSel": sel], in: nil, in: .page) { r in
                    switch r {
                    case .success(let v): emit("AVATAR \(v)")
                    case .failure(let e):
                        let ns = e as NSError
                        emit("AVATAR_ERR \(e.localizedDescription)")
                        emit("AVATAR_ERR_DETAIL \(ns.userInfo)")
                    }
                    let cfg = WKSnapshotConfiguration()
                    cfg.rect = webView.bounds
                    webView.takeSnapshot(with: cfg) { img, _ in
                        if let img, let tiff = img.tiffRepresentation,
                           let rep = NSBitmapImageRep(data: tiff),
                           let png = rep.representation(using: .png, properties: [:]) {
                            try? png.write(to: URL(fileURLWithPath: "/tmp/avatar_\(self.accounts[self.current].slot).png"))
                        }
                        exit(0)
                    }
                }
            }
        }
        if WHO_SLOT != nil && !importFired && isMuseHost(webView.url?.host) {
            importFired = true
            let wait = Double(ProcessInfo.processInfo.environment["MUSE_PROBE_WAIT"] ?? "12") ?? 12
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) {
                let js = """
                return await (async () => {
                  const html = document.documentElement.innerHTML;
                  const emails = [...new Set((html.match(/[\\w.+-]+@[\\w-]+\\.[\\w.]{2,}/g) || []))].slice(0, 12);
                  const emailFields = [...new Set((html.match(/"[a-z_]*email[a-z_]*"\\s*:\\s*"([^"@]+@[^"]+)"/gi) || []))].slice(0, 8);
                  const ls = {};
                  try {
                    for (let i = 0; i < localStorage.length; i++) {
                      const k = localStorage.key(i);
                      ls['LS:' + k] = String(localStorage.getItem(k) || '').slice(0, 60);
                    }
                    for (let i = 0; i < sessionStorage.length; i++) {
                      const k = sessionStorage.key(i);
                      ls['SS:' + k] = String(sessionStorage.getItem(k) || '').slice(0, 60);
                    }
                    if (window.indexedDB && indexedDB.databases) {
                      const dbs = await indexedDB.databases();
                      ls['IDB'] = dbs.map(d => d.name).join(',');
                    }
                  } catch (e) { ls['ERR'] = String(e); }
                  const avatars = [...document.querySelectorAll('img')]
                      .map(i => i.src).filter(s => /avatar|user|profile|googleusercontent|cdn/i.test(s)).slice(0, 4);
                  return JSON.stringify({url: location.href, emails, emailFields, ls, avatars,
                      title: document.title,
                      text: (document.body ? document.body.innerText : '').replace(/\\s+/g, ' ').slice(0, 260)});
                })();
                """
                webView.callAsyncJavaScript(js, arguments: [:], in: nil, in: .page) { r in
                    switch r {
                    case .success(let v): emit("WHO \(v)")
                    case .failure(let e): emit("WHO_ERR \(e.localizedDescription)")
                    }
                    let cfg = WKSnapshotConfiguration()
                    cfg.rect = webView.bounds
                    webView.takeSnapshot(with: cfg) { img, _ in
                        if let img, let tiff = img.tiffRepresentation,
                           let rep = NSBitmapImageRep(data: tiff),
                           let png = rep.representation(using: .png, properties: [:]) {
                            try? png.write(to: URL(fileURLWithPath: "/tmp/who_\(self.accounts[self.current].slot).png"))
                        }
                        exit(0)
                    }
                }
            }
        }

        if PROBE_MODE && !importFired && isMuseHost(webView.url?.host) {
            importFired = true
            let wait = Double(ProcessInfo.processInfo.environment["MUSE_PROBE_WAIT"] ?? "8") ?? 8
            emit("PROBE wait=\(wait)s")
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) {
                let js = """
                return await (async () => {
                  let apiBody = '';
                  let apiStatus = 0;
                  for (const p of ['/api/me', '/api/user', '/api/session']) {
                    try {
                      const r = await fetch(p, {credentials: 'include'});
                      apiStatus = r.status;
                      const t = await r.text();
                      if (r.status !== 404) { apiBody = p + ' => ' + t.slice(0, 200); break; }
                    } catch (e) { apiBody = 'err ' + e.message; }
                  }
                  const b = document.body;
                  const root = document.getElementById('__next') || document.querySelector('main') || null;
                  const html = b ? b.innerHTML : '';
                  const signedIn = apiStatus !== 401 && !/Authentication required/.test(apiBody)
                                   && /傳送訊息|Send message|Send a message/i.test(html);
                  return JSON.stringify({
                    errs: (window.__errs || []).slice(0, 6),
                    rootLen: root ? root.innerHTML.length : -1,
                    visibility: document.visibilityState,
                    url: location.href,
                    children: b ? b.children.length : -1,
                    bodyHtml: b ? b.innerHTML.replace(/\\s+/g, ' ').slice(0, 400) : '',
                    hasSignIn: /sign in|log in|登入|登录/i.test(b ? b.innerHTML : ''),
                    hasSend: /傳送訊息|Send message|Send a message/i.test(b ? b.innerHTML : ''),
                    loggedIn: signedIn,
                    api: apiStatus,
                    apiBody: apiBody
                  });
                })();
                """

                // 偵測到「一鍵登入」卡片（殘留 hatch_native_auth_device）就自動點一次
                let clickJS = """
                return await (async () => {
                  const cands = [...document.querySelectorAll('button, a, div[role="button"]')]
                      .filter(e => e.offsetParent !== null);
                  const label = (e) => (e.innerText || '').replace(/\\s+/g, '').trim();
                  const want = ['登入', '登入Muse', 'Login', 'Signin', 'Continue', '登入帳號'];
                  const hits = cands.filter(e => want.includes(label(e)));
                  if (!hits.length) return 'no-button';
                  // 取最寬的（卡片內的整寬主按鈕），避開頁首小按鈕與標題
                  hits.sort((a, b) => b.getBoundingClientRect().width - a.getBoundingClientRect().width);
                  const best = hits[0];
                  const r = best.getBoundingClientRect();
                  const o = {bubbles: true, cancelable: true, view: window,
                             clientX: r.x + r.width / 2, clientY: r.y + r.height / 2,
                             button: 0, pointerId: 1, isPrimary: true};
                  best.dispatchEvent(new PointerEvent('pointerdown', o));
                  best.dispatchEvent(new MouseEvent('mousedown', o));
                  best.dispatchEvent(new PointerEvent('pointerup', o));
                  best.dispatchEvent(new MouseEvent('mouseup', o));
                  best.dispatchEvent(new MouseEvent('click', o));
                  return 'clicked:' + label(best) + ' w=' + Math.round(r.width);
                })();
                """

                var autoTried = false

                func snapshotAndExit() {
                    let cfg = WKSnapshotConfiguration()
                    cfg.rect = webView.bounds
                    webView.takeSnapshot(with: cfg) { img, err in
                        if let img, let tiff = img.tiffRepresentation,
                           let rep = NSBitmapImageRep(data: tiff),
                           let png = rep.representation(using: .png, properties: [:]) {
                            try? png.write(to: URL(fileURLWithPath: "/tmp/musedock_page.png"))
                            emit("SNAP ok \(Int(img.size.width))x\(Int(img.size.height))")
                        } else {
                            emit("SNAP fail \(String(describing: err))")
                        }
                        emit("RESULT done")
                        exit(0)
                    }
                }

                func probe() {
                    webView.callAsyncJavaScript(js, arguments: [:], in: nil, in: .page) { result in
                        var signedIn = false
                        switch result {
                        case .success(let v):
                            emit("PAGE \(v)")
                            signedIn = String(describing: v).contains("\"loggedIn\":true")
                            if self.current < self.accounts.count {
                                self.accounts[self.current].loggedIn = signedIn
                                Store.save(self.accounts)
                                emit("LOGIN name=\(self.accounts[self.current].name) loggedIn=\(signedIn)")
                            }
                        case .failure(let e):
                            emit("JSERR \(e.localizedDescription)")
                            if self.current < self.accounts.count {
                                self.accounts[self.current].loggedIn = false
                                Store.save(self.accounts)
                            }
                        }

                        let auto = ProcessInfo.processInfo.environment["MUSE_AUTOLOGIN"] == "1"
                        if !signedIn && auto && !autoTried {
                            autoTried = true
                            webView.callAsyncJavaScript(clickJS, arguments: [:], in: nil, in: .page) { r in
                                if case .success(let cv) = r { emit("AUTOLOGIN \(cv)") }
                                else { emit("AUTOLOGIN js-fail") }
                                DispatchQueue.main.asyncAfter(deadline: .now() + 12) { probe() }
                            }
                            return
                        }
                        snapshotAndExit()
                    }
                }

                probe()
            }
        }

        guard let t = webView.title, !t.isEmpty, accounts.indices.contains(current),
              webViews[accounts[current].storeID] === webView else { return }
        statusLabel.stringValue = subtitle(for: current)
    }

    /// 狀態列主文字。`accounts.json` 讀不懂時把「不寫入」掛在後面——
    /// 使用者改名字、匯入、刪帳號都會「看起來成功」，不講清楚會被當成 bug 回報。
    func subtitle(for index: Int) -> String {
        let acc = accounts[index]
        let state = loginStates[acc.storeID] ?? "unknown"
        let label = loginIndicatorText(state, lastKnown: acc.loggedIn)
        let base = "⌘\(acc.slot) 切換 · \(acc.name) · \(label) · 網頁 \(webViews.count)"
        guard Store.frozen else { return base }
        return base + " · ⚠︎ 資料檔毀損，本次不寫入"
    }

    /// 只在 GUI 下提示一次；CLI／自測不彈窗，免得卡住自動流程。
    func warnIfStoreFrozen() {
        guard Store.frozen, !PROBE_MODE, WHO_SLOT == nil, AVATAR_SLOT == nil,
              ProcessInfo.processInfo.environment["MUSE_STORE_SELFTEST"] == nil,
              !KEYTEST else { return }
        let a = NSAlert()
        a.messageText = "accounts.json 讀不懂，已停止寫入"
        a.informativeText = """
        檔案存在但內容解析失敗，為了不覆蓋你原有的帳號清單，這次啟動不會寫入任何變更。
        原檔已備份為 \(Store.brokenBackup ?? "（備份失敗）")（位於 \(Store.dir.path)）。

        可以這樣處理：先把備份改名回 accounts.json 並修好格式，或直接把壞檔移走再啟動。
        """
        a.alertStyle = .critical
        a.addButton(withTitle: "知道了，先開著")
        a.runModal()
        emit("STORE_FROZEN alert shown")
    }
}

// MARK: - Netscape cookies.txt 解析

enum CookieParser {
    static func parse(netscape: String) -> [HTTPCookie] {
        var out: [HTTPCookie] = []
        for raw in netscape.split(separator: "\n", omittingEmptySubsequences: true) {
            var line = String(raw).trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            var httpOnly = false
            if line.hasPrefix("#HttpOnly_") {
                httpOnly = true
                line = String(line.dropFirst("#HttpOnly_".count))
            } else if line.hasPrefix("#") {
                continue
            }
            let parts = line.components(separatedBy: "\t")
            guard parts.count >= 7 else { continue }
            let domain = parts[0]
            let path = parts[2]
            let secure = parts[3].uppercased() == "TRUE"
            let expiry = TimeInterval(parts[4]) ?? 0
            let name = parts[5]
            let value = parts[6]
            guard !name.isEmpty, !domain.isEmpty else { continue }
            var props: [HTTPCookiePropertyKey: Any] = [
                .domain: domain,
                .path: path.isEmpty ? "/" : path,
                .name: name,
                .value: value,
            ]
            if secure { props[.secure] = "TRUE" }
            if httpOnly { props[.init("HttpOnly")] = "TRUE" }
            if expiry > 0 { props[.expires] = Date(timeIntervalSince1970: expiry) }
            if let c = HTTPCookie(properties: props) { out.append(c) }
        }
        return out
    }
}

// MARK: - 單一實例鎖

/// 兩個行程同時跑會共用同一份 accounts.json，後寫的整檔覆蓋先寫的（會丟帳號）。
/// 用 `flock` 仲裁：鎖由 kernel 在行程結束（含 crash、pkill -9）時自動釋放，
/// 不會出現「殘留鎖要手動清」的問題，這是它比 pid 檔可靠的地方。
enum InstanceLock {
    /// 跟 `accounts.json` 放同一個目錄：`MUSE_STATE_DIR` 換目錄時，鎖也跟著換，
    /// 示範用的行程才不會被真實實例擋掉（反過來也一樣）。
    static var lockPath: String { Store.dir.appendingPathComponent("instance.lock").path }

    /// 取排他鎖。成功回傳 fd（**保持開啟就等於持鎖**，不可 close），失敗回傳 nil。
    static func acquire() -> Int32? {
        let fd = open(lockPath, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { return nil }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { close(fd); return nil }
        ftruncate(fd, 0)
        let text = "\(getpid())\n"          // 只為了讓後來的失敗方能印出「是誰佔著」
        _ = text.withCString { write(fd, $0, strlen($0)) }
        return fd
    }

    /// 持鎖者的 pid，僅供提示用（讀不到就 nil）
    static func holderPID() -> pid_t? {
        guard let s = try? String(contentsOfFile: lockPath, encoding: .utf8) else { return nil }
        return pid_t(s.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    static let showNotification = NSNotification.Name("local.sulipa.musedock.show")

    /// 叫醒既有實例。先發分散式通知請它把視窗叫回——使用者可能已經把視窗關了
    /// （常駐模式下只是 orderOut），單純 activate 對這種 App 沒有效果。
    static func activateExisting() {
        DistributedNotificationCenter.default().postNotificationName(
            showNotification, object: nil, userInfo: nil, deliverImmediately: true)
        NSRunningApplication
            .runningApplications(withBundleIdentifier: "local.sulipa.musedock")
            .first?
            .activate(options: [.activateAllWindows])
    }
}

// MARK: - 進入點

/// 把視窗叫到最前面。macOS 14 起 `activate(ignoringOtherApps:)` 會被「協作式激活」
/// 拒絕——背景啟動的行程試圖搶前台，系統讓它 active 一瞬間又打回 resign，反覆橫跳。
/// 所以這裡不用 `.activateIgnoringOtherApps`，只溫和地請求激活；使用者點擊視窗時
/// 系統自然會把 App 帶到前台，那才是可靠的激活路徑。
func activateApp() {
    NSRunningApplication.current.activate(options: [.activateAllWindows])
}

/// 延遲重試激活：啟動時 window 尚未真正 ready，第一次 activate 可能無效。
/// run loop 空轉一輪後再補一次。
func activateAppRetry() {
    DispatchQueue.main.async { activateApp() }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { activateApp() }
}

let SNAPSHOT = ProcessInfo.processInfo.environment["MUSE_SNAPSHOT"] == "1"
/// 示範／截圖模式：搭配 `MUSE_STATE_DIR` 指向假資料，不做登入探測與指紋取樣
let DEMO = ProcessInfo.processInfo.environment["MUSE_DEMO"] == "1"
let RESOURCE_SELFTEST = DEMO && ProcessInfo.processInfo.environment["MUSE_RESOURCE_SELFTEST"] == "1" && ProcessInfo.processInfo.environment["MUSE_STATE_DIR"] != nil
let IMPORT_FILE = ProcessInfo.processInfo.environment["MUSE_IMPORT_FILE"]
let IMPORT_ACCOUNT = ProcessInfo.processInfo.environment["MUSE_IMPORT_ACCOUNT"] ?? "1"
let CHROME_APPLY = ProcessInfo.processInfo.environment["MUSE_CHROME_APPLY"]
let PROBE_MODE = IMPORT_FILE != nil || CHROME_APPLY != nil
let WHO_SLOT = Int(ProcessInfo.processInfo.environment["MUSE_WHO"] ?? "")
let AVATAR_SLOT = Int(ProcessInfo.processInfo.environment["MUSE_AVATAR_PROBE"] ?? "")
/// 自檢：切換帳號後印出「⌘V 有沒有選單項接、第一響應者在不在 WebView 裡」
let KEYTEST = ProcessInfo.processInfo.environment["MUSE_KEYTEST"] == "1"
/// 自檢：模擬「選單 ⌘n → switchTo → probeFocus 決策」鏈路，驗證熱鍵切換
let HOTKEY_TEST = ProcessInfo.processInfo.environment["MUSE_HOTKEY_TEST"] == "1"
/// 不想讓切換帳號時自動把游標放進輸入框，就設這個
let NO_AUTOFOCUS = ProcessInfo.processInfo.environment["MUSE_NO_AUTOFOCUS"] == "1"
var importFired = false
var avatarFired = false

func render(_ view: NSView, to path: String) {
    view.layoutSubtreeIfNeeded()
    guard view.bounds.width > 1, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
        emit("render failed: \(path) bounds=\(view.bounds)")
        return
    }
    view.cacheDisplay(in: view.bounds, to: rep)
    guard let png = rep.representation(using: .png, properties: [:]) else { return }
    try? png.write(to: URL(fileURLWithPath: path))
    emit("wrote \(path) \(Int(view.bounds.width))x\(Int(view.bounds.height))")
}

setvbuf(stdout, nil, _IONBF, 0)

// ── 日誌落盤 ─────────────────────────────────────────────────────────────
// 從 Dock／open 啟動時 stdout 接到 /dev/null，118 個 print 全部消失，
// 於是每次排查都得「用環境變數重跑一次自測」才能看到結論。改成同時寫檔案：
// 終端看得到（開發時習慣不變），關掉之後還留一份（使用者回報時能直接要）。
enum Log {
    /// 用 MUSE_STATE_DIR 跑示範／自測時，日誌跟著狀態檔走，不污染真實那份
    static let url: URL = {
        if let custom = ProcessInfo.processInfo.environment["MUSE_STATE_DIR"], !custom.isEmpty {
            return URL(fileURLWithPath: custom, isDirectory: true)
                .appendingPathComponent("musedock.log")
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/MuseDock.log")
    }()
    static let maxBytes = 4 * 1024 * 1024        // 4MB，只留兩份
    static var handle: FileHandle?
    static let lock = NSLock()
    static var writes = 0

    static func setup() {
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(),
                                withIntermediateDirectories: true)
        rotateIfNeeded()
        if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.appendingPathExtension("1").path)
        handle = try? FileHandle(forWritingTo: url)
        _ = try? handle?.seekToEndOfFile()
    }

    static func rotateIfNeeded() {
        let fm = FileManager.default
        let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? Int ?? 0
        guard size > maxBytes else { return }
        let old = url.appendingPathExtension("1")
        try? fm.removeItem(at: old)
        try? fm.moveItem(at: url, to: old)
    }

    static func write(_ line: String) {
        lock.lock()
        defer { lock.unlock() }
        guard let h = handle, let data = (line + "\n").data(using: .utf8) else { return }
        try? h.write(contentsOf: data)
        writes += 1
        // 每 512 行才查一次大小：長跑（常駐選單列）才不會把目錄 stat 爆
        if writes % 512 == 0 {
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int ?? 0
            if size > maxBytes {
                try? h.close()
                rotateIfNeeded()
                handle = try? FileHandle(forWritingTo: url)
            }
        }
    }
}

Log.setup()
emit("=== MuseDock \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev") pid=\(getpid()) \(ISO8601DateFormatter().string(from: Date())) log=\(Log.url.path)")

/// 取代 `print`：終端與日誌檔各寫一份。參數語意與 `print` 相同（空格分隔、換行結尾）。
func emit(_ items: Any...) {
    let line = items.map { String(describing: $0) }.joined(separator: " ")
    fputs(line + "\n", stdout)
    Log.write(line)
}

// ── 單一實例：只有「一般啟動」與「會寫 accounts.json 的 CLI」才搶鎖 ──
// 唯讀自測（快照、列 Profile、狀態列結構）允許與執行中的實例並存，
// 否則開發時每次都要先關掉 App 才能截圖／診斷。
let ENV = ProcessInfo.processInfo.environment
let READONLY_CLI = ["MUSE_CHROME_LIST", "MUSE_CHROME_IMPORT", "MUSE_STATUS_TEST",
                    "MUSE_CLOSE_TEST", "MUSE_SNAPSHOT", "MUSE_WHO", "MUSE_AUTOSTART",
                    "MUSE_AVATAR_PROBE", "MUSE_IMPORT_PRECHECK"]
    .contains { ENV[$0] != nil }
let WRITING_CLI = ["MUSE_DROP_SLOT", "MUSE_WIPE_SLOT", "MUSE_IMPORT_FILE", "MUSE_CHROME_APPLY",
                   "MUSE_STORE_SELFTEST", "MUSE_STORE_BROKEN_TEST", "MUSE_IDLE_TEST",
                   "MUSE_AVATAR_TEST"]
    .contains { ENV[$0] != nil }

var instanceLockFD: Int32 = -1
if !READONLY_CLI {
    if let fd = InstanceLock.acquire() {
        instanceLockFD = fd          // 保持開啟直到行程結束；close 就等於放鎖
        emit("INSTANCE_LOCK acquired pid=\(getpid())")
    } else {
        let holder = InstanceLock.holderPID().map(String.init) ?? "不明"
        if WRITING_CLI {
            // 寫入型 CLI 絕不與執行中的實例並存，否則兩邊先後寫檔會丟帳號
            emit("REFUSE 另一個 MuseDock 正在執行（pid \(holder)）；此命令會改寫 accounts.json，已中止")
            emit("請先結束它：⌘Q，或選單列 → 結束 MuseDock")
            exit(3)
        }
        emit("SINGLE_INSTANCE already running pid=\(holder)，已叫回既有視窗")
        InstanceLock.activateExisting()
        exit(0)
    }
}

// 自查：連續寫入 accounts.json（內容不變），驗證「讀取端永遠拿到完整 JSON」。
// 搭配外部輪詢使用：一邊跑這個、一邊讓 python 迴圈解析檔案，不該出現任何半截檔。
if ENV["MUSE_STORE_SELFTEST"] == "1" {
    let list = Store.load()
    emit("STORE_SELFTEST begin accounts=\(list.count) rounds=200")
    for i in 0..<200 {
        Store.save(list)
        if i % 50 == 0 { emit("  wrote \(i)") }
    }
    let readable = (try? Data(contentsOf: Store.file)).flatMap { try? JSONDecoder().decode([Account].self, from: $0) } != nil
    guard var raw = try? Data(contentsOf: Store.file) else { exit(8) }
    raw.append(10)
    do { try raw.write(to: Store.file, options: .atomic) } catch { exit(8) }
    Store.save(list)
    let preserved = (try? Data(contentsOf: Store.file)) == raw && Store.frozen
    let ok = readable && preserved
    emit("STORE_SELFTEST readable=\(readable) conflictPreserved=\(preserved) result=\(ok ? "PASS" : "FAIL")")
    exit(ok ? 0 : 8)
}

// 自查：accounts.json 存在但解不出結構時，必須「備份 + 只讀」，絕不能覆蓋成種子帳號。
// 這條路徑在真實世界對應「舊版 App 讀到新版欄位」——一旦覆蓋就是全帳號消失。
if ENV["MUSE_STORE_BROKEN_TEST"] == "1" {
    let before = (try? Data(contentsOf: Store.file)) ?? Data()
    let list = Store.load()
    let afterLoad = (try? Data(contentsOf: Store.file)) ?? Data()
    let backupURL = Store.brokenBackup.map { Store.dir.appendingPathComponent($0) }
    let backupOK = backupURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
    let backupSame = backupURL.flatMap { try? Data(contentsOf: $0) } == before
    emit("STORE_BROKEN_TEST bytes=\(before.count) frozen=\(Store.frozen) accounts=\(list.count) backup=\(Store.brokenBackup ?? "nil") backupOK=\(backupOK) backupSame=\(backupSame)")
    Store.save(list)                       // 應該被 frozen 擋下
    let afterSave = (try? Data(contentsOf: Store.file)) ?? Data()
    let unchanged = afterLoad == before && afterSave == before
    let pass = Store.frozen && backupOK && backupSame && unchanged && list.count == 2
    emit("STORE_BROKEN_TEST unchanged=\(unchanged) result=\(pass ? "PASS" : "FAIL")")
    exit(pass ? 0 : 8)
}

let app = NSApplication.shared
app.setActivationPolicy(RESOURCE_SELFTEST ? .accessory : .regular)

// 命令列自測：列出 Chrome Profile
if ProcessInfo.processInfo.environment["MUSE_CHROME_LIST"] == "1" {
    let list = ChromeCookies.profiles()
    // 只讀：這個模式是給「匯入前看一眼」用的，不該因為跑一次就把 accounts.json 修補或建出來
    let existing = Store.peek()
    emit("CHROME installed=\(ChromeCookies.isInstalled) profiles=\(list.count)")
    for p in list {
        // already=<slot>：這個來源目錄已經被哪個帳號佔用；"-" 代表還沒匯入過
        let owner = existing.first { !$0.profileDir.isEmpty && $0.profileDir == p.dir }
        emit("  \(p.dir) | \(p.name) | \(p.email) | cookies=\(p.cookieCount) | last=\(p.lastUsedText) | already=\(owner.map { String($0.slot) } ?? "-")")
    }
    exit(0)
}

// Deprecated diagnostic: never print or export session credentials.
if ProcessInfo.processInfo.environment["MUSE_CHROME_IMPORT"] != nil {
    emit("CHROME_IMPORT diagnostic disabled")
    exit(3)
}

let controller = Controller()
app.delegate = controller

if RESOURCE_SELFTEST {
    guard controller.accounts.count == 2 else { emit("RESOURCE_SELFTEST FAIL fixture"); exit(8) }
    let first = controller.accounts[0].storeID
    let second = controller.accounts[1].storeID
    func check(_ condition: Bool, _ label: String) {
        emit("RESOURCE_SELFTEST \(label)=\(condition ? "PASS" : "FAIL")")
        if !condition { exit(8) }
    }
    func later(_ seconds: Double, _ body: @escaping () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: body)
    }
    later(1.5) {
        guard let w = controller.webViews[first] else { exit(8) }
        w.evaluateJavaScript("document.querySelector('textarea').value='demo-draft'") { _, err in
            check(err == nil, "fixture")
            controller.select(1)
            later(1.0) {
                check(controller.webViews[first] != nil && controller.webViews[second] != nil, "draft_protected")
                check(controller.webViews[first]?.configuration.websiteDataStore !== controller.webViews[second]?.configuration.websiteDataStore, "isolated_stores")
                w.evaluateJavaScript("document.querySelector('textarea').value=''") { _, err in
                    check(err == nil, "clear_fixture")
                    controller.releaseIdleWebViews()
                    later(1.0) {
                        check(controller.webViews[first] == nil && controller.webViews[second] != nil, "idle_released")
                        controller.select(0)
                        later(1.0) {
                            check(controller.webViews[first] != nil && controller.webViews[first] !== w, "recreated")
                            controller.releaseIdleWebViews()
                            controller.window.orderOut(nil)
                            controller.releaseIdleWebViews()
                            later(1.0) {
                                check(controller.webViews.isEmpty, "hidden_released")
                                controller.window.orderBack(nil)
                                controller.restoreCurrentIfNeeded()
                                later(1.0) {
                                    check(controller.webViews[first] != nil, "window_restored")
                                    emit("RESOURCE_SELFTEST PASS")
                                    exit(0)
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    later(25) { emit("RESOURCE_SELFTEST FAIL timeout"); exit(8) }
    app.run()
}

// 命令列自測：檢查選單列項目結構
if ProcessInfo.processInfo.environment["MUSE_STATUS_TEST"] == "1" {
    let m = NSMenu()
    controller.rebuildStatusMenu(m)
    emit("STATUS item=\(controller.statusItem != nil) hasIcon=\(controller.statusItem?.button?.image != nil) items=\(m.items.count)")
    for it in m.items {
        if it.isSeparatorItem { emit("  ---"); continue }
        let mark = it.state == .on ? "◉" : "○"
        let sub = it.submenu != nil ? " ▸(\(it.submenu?.items.count ?? 0))" : ""
        emit("  \(mark) \(it.title)\(sub)")
    }
    exit(0)
}

// 命令列自測：匯入前的重複預檢（只算文案，不彈窗、不寫任何資料）
// 用法：MUSE_IMPORT_PRECHECK="Profile 11" → 印出 already=<slot> 與「會問什麼」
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
    emit("PRECHECK dir=\(dir) already=\(controller.accounts[owner].slot) owner=\(controller.accounts[owner].name)"
         + " target=\(controller.accounts[target].slot) same=\(owner == target) confirm=\(text.confirm) title=\(text.title)")
    exit(0)
}

// 命令列自測：關窗後是否仍在執行（常駐行為）
if ProcessInfo.processInfo.environment["MUSE_CLOSE_TEST"] == "1" {
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
        controller.window.performClose(nil)
        emit("AFTER_CLOSE visible=\(controller.window.isVisible) statusItem=\(controller.statusItem != nil)")
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
        emit("STILL_RUNNING windows=\(NSApp.windows.count)")
        exit(0)
    }
    app.run()
}

if let cmd = ProcessInfo.processInfo.environment["MUSE_AUTOSTART"] {
    controller.autostartCLI(cmd)
    exit(0)
} else if let s = ProcessInfo.processInfo.environment["MUSE_WIPE_SLOT"], let slot = Int(s) {
    controller.wipeBySlot(slot: slot)
    app.run()
} else if ProcessInfo.processInfo.environment["MUSE_IDLE_TEST"] == "1" {
    controller.runIdleTest()
    app.run()
} else if let s = ProcessInfo.processInfo.environment["MUSE_DROP_SLOT"], let slot = Int(s) {
    controller.dropAccount(slot: slot)
    app.run()
} else if let slot = WHO_SLOT {
    controller.probeWho(slot: slot)
    app.run()
} else if let s = ProcessInfo.processInfo.environment["MUSE_AVATAR_TEST"], let slot = Int(s) {
    controller.runAvatarTest(slot: slot)
    app.run()
} else if let slot = AVATAR_SLOT {
    controller.probeAvatar(slot: slot)
    app.run()
} else if let f = IMPORT_FILE {
    controller.runImport(account: IMPORT_ACCOUNT, file: f)
    app.run()
} else if let dir = CHROME_APPLY {
    controller.applyChromeImport(dir: dir)
    app.run()
} else if SNAPSHOT {
    let shots: [(String, NSAppearance.Name)] = [("dark", .darkAqua), ("light", .aqua)]
    for (tag, name) in shots {
        let appearance = NSAppearance(named: name)
        controller.window.appearance = appearance
        controller.sidebarView?.appearance = appearance
        controller.window.contentView?.layoutSubtreeIfNeeded()
        controller.window.contentView?.needsDisplay = true
        controller.sidebarView?.needsDisplay = true
        render(controller.sidebarView, to: "/tmp/musedock_sidebar_\(tag).png")
        render(controller.window.contentView!, to: "/tmp/musedock_window_\(tag).png")
    }
    exit(0)
}

app.run()
