import AppKit
import IOKit.ps
import ServiceManagement

// MARK: - バッテリー情報

struct BatteryInfo {
    enum State {
        case discharging(minutes: Int?)   // nil = 計算中
        case charging(minutes: Int?)      // 満充電までの時間。nil = 計算中
        case charged                      // 満充電
        case acNotCharging(minutes: Int?) // 電源接続中だが充電していない。消費が上回る場合は残り稼働時間
    }

    var percent: Int
    var state: State
    /// minutes が macOS の推定値でない場合の出所（詳細表示の注記用）。nil = macOS の値
    var estimateNote: String?
    var adapterWatts: Int?
    /// 低電力モードが現在有効か（「バッテリー使用時のみ」設定で電源接続中なら false）
    var lowPowerMode = false
    /// お出かけモード（pmset disablesleep = 1。フタを閉じてもスリープしない）が有効か
    var sleepDisabled = false

    static func current(estimator: CurrentEstimator) -> BatteryInfo? {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] else {
            return nil
        }
        for source in list {
            guard let desc = IOPSGetPowerSourceDescription(blob, source)?.takeUnretainedValue() as? [String: Any],
                  desc[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
                  let current = desc[kIOPSCurrentCapacityKey] as? Int,
                  let max = desc[kIOPSMaxCapacityKey] as? Int, max > 0 else {
                continue
            }
            let percent = Int((Double(current) / Double(max) * 100).rounded())
            let onAC = desc[kIOPSPowerSourceStateKey] as? String == kIOPSACPowerValue
            let isCharging = desc[kIOPSIsChargingKey] as? Bool ?? false
            let isCharged = desc[kIOPSIsChargedKey] as? Bool ?? false

            func minutes(_ key: String) -> Int? {
                guard let m = desc[key] as? Int, m >= 0 else { return nil }
                return m
            }

            // macOS が時間を返さない場合（計算中・電源接続中なのに放電している等）は
            // スマートバッテリーの電流値と容量から自前で計算する
            let raw = estimator.sample()
            var estimateNote: String?
            func orEstimate(_ m: Int?, _ fallback: Int?) -> Int? {
                if let m { return m }
                if fallback != nil { estimateNote = raw?.note }
                return fallback
            }

            let state: State
            if !onAC {
                state = .discharging(minutes: orEstimate(minutes(kIOPSTimeToEmptyKey), raw?.minutesToEmpty))
            } else if isCharging {
                state = .charging(minutes: orEstimate(minutes(kIOPSTimeToFullChargeKey), raw?.minutesToFull))
            } else if isCharged || percent >= 100 {
                state = .charged
            } else {
                state = .acNotCharging(minutes: orEstimate(nil, raw?.minutesToEmpty))
            }
            let watts = (IOPSCopyExternalPowerAdapterDetails()?.takeRetainedValue() as? [String: Any])?[kIOPSPowerAdapterWattsKey] as? Int
            return BatteryInfo(percent: percent, state: state, estimateNote: estimateNote, adapterWatts: onAC ? watts : nil,
                               lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled)
        }
        return nil
    }

    /// メニューバー用。時刻表示と見分けやすいよう "5h44m" 形式にする
    static func compact(_ m: Int) -> String {
        String(format: "%dh%02dm", m / 60, m % 60)
    }

    static func format(_ m: Int) -> String {
        String(format: "%d:%02d", m / 60, m % 60)
    }

    /// メニューバー下段の文字列
    var bottomLine: String {
        switch state {
        case .discharging(let m): return m.map { Self.compact($0) } ?? "計算中"
        case .charging(let m): return "⚡︎" + (m.map { Self.compact($0) } ?? "計算中")
        case .charged: return "満充電"
        case .acNotCharging(let m): return m.map { Self.compact($0) } ?? "接続中"
        }
    }

    /// 下段の先頭に付ける SF Symbol。電源接続を認識していることを示す
    var bottomSymbol: String? {
        if case .acNotCharging = state { return "powerplug.fill" }
        return nil
    }

    /// 電池アイコンを稲妻付きにするか（実際に充電されている／満充電のときのみ）
    var showsBolt: Bool {
        switch state {
        case .charging, .charged: return true
        case .discharging, .acNotCharging: return false
        }
    }

    /// メニュー内の詳細表示
    var detailLines: [String] {
        let adapter = adapterWatts.map { "電源：電源アダプタ（\($0)W）" } ?? "電源：電源アダプタ"
        let note = estimateNote.map { "（\($0)）" } ?? ""
        switch state {
        case .discharging(let m):
            return ["電源：バッテリー", m.map { "残り稼働時間：\(Self.format($0))\(note)" } ?? "残り稼働時間：計算中…"]
        case .charging(let m):
            return [adapter + " 充電中", m.map { "満充電まで：\(Self.format($0))\(note)" } ?? "満充電まで：計算中…"]
        case .charged:
            return [adapter, "満充電"]
        case .acNotCharging(let m):
            if let m {
                return [adapter + " 充電されていません", "出力不足のためバッテリーが減っています", "残り稼働時間：\(Self.format(m))\(note)"]
            }
            return [adapter + " 充電されていません", "充電保留中（最適化充電など）"]
        }
    }
}

// MARK: - 電流値からの残り時間推定

/// AppleSmartBattery の電流（mA）と残り容量（mAh）から時間を求める。
/// 低出力の電源（モバイルバッテリー等）では接続／切断が数秒ごとに切り替わり
/// macOS が時間を返さないため、その間も時間を表示する目的で使う。
/// 瞬間の電流は負荷で数倍変動するため、直近 window 秒の平均を使い、
/// minSpan 秒分のデータがたまるまでは結果を返さない（表示は「計算中」）。
/// ただしスリープ復帰・電源抜き差しの直後は macOS が 1〜2 分ほど時間を返さない一方で、
/// バッテリー本体の平均値（AvgTimeToEmpty / AvgTimeToFull）は有効なことが多いため、
/// それが有効ならデータがたまるのを待たずに優先して使う。
final class CurrentEstimator {
    struct Result {
        var minutesToEmpty: Int?
        var minutesToFull: Int?
        var note: String?
    }

    private let minCurrent = 50.0       // mA。これ未満は誤差とみなし計算しない
    private let window: TimeInterval = 120
    private let minSpan: TimeInterval = 30
    private let minInterval: TimeInterval = 4 // 通知が連続しても平均が偏らないよう間引く
    private var samples: [(date: Date, current: Double)] = []

    func sample(now: Date = Date()) -> Result? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }

        func prop(_ key: String) -> Any? {
            IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
        }
        guard let amperage = (prop("InstantAmperage") ?? prop("Amperage")) as? Int,
              let data = prop("BatteryData") as? [String: Any],
              let remaining = data["RemainingCapacity"] as? Int,
              let full = data["FullChargeCapacity"] as? Int, full > 0 else {
            return nil
        }

        // 履歴は常に記録しておき、バッテリー本体の値が無効になったときにすぐ切り替えられるようにする
        let average = record(Double(amperage), at: now)

        // バッテリー本体の平均値。65535 は「無効」を表す
        func batteryMinutes(_ key: String) -> Int? {
            guard let m = prop(key) as? Int, m > 0, m < 65535 else { return nil }
            return m
        }
        if amperage < 0, let m = batteryMinutes("AvgTimeToEmpty") {
            return Result(minutesToEmpty: m, minutesToFull: nil, note: "バッテリーの平均値")
        }
        if amperage > 0, let m = batteryMinutes("AvgTimeToFull") {
            return Result(minutesToEmpty: nil, minutesToFull: m, note: "バッテリーの平均値")
        }

        guard let average else { return Result() }
        if average < 0 {
            return Result(minutesToEmpty: Int(Double(remaining) / -average * 60), minutesToFull: nil, note: "電流値から推定")
        }
        return Result(minutesToEmpty: nil, minutesToFull: Int(Double(max(full - remaining, 0)) / average * 60), note: "電流値から推定")
    }

    /// サンプルを記録し、十分なデータがあれば直近の平均電流を返す
    func record(_ current: Double, at now: Date) -> Double? {
        // 電流がほぼ 0、または充電⇔放電の向きが変わったら履歴を捨てる
        guard abs(current) >= minCurrent else {
            samples.removeAll()
            return nil
        }
        if let last = samples.last, (last.current < 0) != (current < 0) {
            samples.removeAll()
        }
        if let last = samples.last, now.timeIntervalSince(last.date) < minInterval {
            // 間引き：直近サンプルの値だけ更新する
            samples[samples.count - 1].current = current
        } else {
            samples.append((now, current))
        }
        samples.removeAll { now.timeIntervalSince($0.date) > window }

        guard let first = samples.first, now.timeIntervalSince(first.date) >= minSpan else { return nil }
        return samples.map(\.current).reduce(0, +) / Double(samples.count)
    }
}

// MARK: - メニューバー画像の描画

enum StatusImageRenderer {
    static let height: CGFloat = 22

    static func render(_ info: BatteryInfo) -> NSImage {
        // 低電力モード中は電池アイコンだけ色付きにするため、テンプレート画像にできない。
        // その場合の文字色は描画時のアピアランス（メニューバーのライト/ダーク）から解決する
        let colored = info.lowPowerMode
        let font = NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .medium)
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .right
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: colored ? NSColor.labelColor : NSColor.black,
            .paragraphStyle: paragraph,
        ]
        let top = NSAttributedString(string: "\(info.percent)%", attributes: attrs)
        let bottom = NSMutableAttributedString(string: info.bottomLine, attributes: attrs)
        var symbolConfig = NSImage.SymbolConfiguration(pointSize: 8, weight: .semibold)
        if colored {
            symbolConfig = symbolConfig.applying(.init(paletteColors: [.labelColor]))
        }
        if let name = info.bottomSymbol,
           let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
               .withSymbolConfiguration(symbolConfig) {
            let attachment = NSTextAttachment()
            attachment.image = symbol
            attachment.bounds = NSRect(x: 0, y: -1, width: symbol.size.width, height: symbol.size.height)
            bottom.insert(NSAttributedString(string: "\u{2009}", attributes: attrs), at: 0)
            bottom.insert(NSAttributedString(attachment: attachment), at: 0)
            bottom.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: bottom.length))
        }
        let textWidth = ceil(max(top.size().width, bottom.size().width))

        let icon = batteryIcon(info)
        let iconSize = icon?.size ?? .zero
        let gap: CGFloat = 4
        // お出かけモード中は電池アイコンの左に人のマークを出し、消し忘れに気づけるようにする
        let odekake = info.sleepDisabled ? odekakeIcon(colored: colored) : nil
        let odekakeWidth = odekake.map { $0.size.width + 2 } ?? 0
        let width = odekakeWidth + iconSize.width + gap + textWidth

        let image = NSImage(size: NSSize(width: width, height: height), flipped: false) { _ in
            if let odekake {
                let y = (height - odekake.size.height) / 2
                odekake.draw(in: NSRect(x: 0, y: y, width: odekake.size.width, height: odekake.size.height))
            }
            if let icon {
                let y = (height - iconSize.height) / 2
                icon.draw(in: NSRect(x: odekakeWidth, y: y, width: iconSize.width, height: iconSize.height))
            }
            let x = odekakeWidth + iconSize.width + gap
            let lineHeight = height / 2
            // 各行を半分の高さに収め、上下に詰めて配置する
            top.draw(in: NSRect(x: x, y: lineHeight - 1.5, width: textWidth, height: lineHeight + 1.5))
            bottom.draw(in: NSRect(x: x, y: -1, width: textWidth, height: lineHeight + 1.5))
            return true
        }
        // 通常時はテンプレート画像にしてライト/ダーク・壁紙色に自動追従させる
        image.isTemplate = !colored
        return image
    }

    private static func odekakeIcon(colored: Bool) -> NSImage? {
        var config = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
        if colored {
            config = config.applying(.init(paletteColors: [.labelColor]))
        }
        return NSImage(systemSymbolName: "figure.walk", accessibilityDescription: "お出かけモード")?
            .withSymbolConfiguration(config)
    }

    /// 電池アイコン。外枠は SF Symbol（battery.0percent）を使い、中身は残量 % に比例した幅で描く。
    /// 充電中・満充電は中央に稲妻を重ねる（稲妻の周囲を抜いて中身と区別する）
    private static func batteryIcon(_ info: BatteryInfo) -> NSImage? {
        let color: NSColor = info.lowPowerMode ? .systemYellow : .black  // 低電力モードは macOS 標準に合わせて黄色
        let config = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)
            .applying(.init(paletteColors: [color]))
        guard let outline = NSImage(systemSymbolName: "battery.0percent", accessibilityDescription: "バッテリー")?
            .withSymbolConfiguration(config) else { return nil }
        let bolt = info.showsBolt
            ? NSImage(systemSymbolName: "bolt.fill", accessibilityDescription: nil)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 7.5, weight: .heavy)
                    .applying(.init(paletteColors: [color])))
            : nil
        let size = outline.size
        // battery.0percent（15pt, 26x13）の内側の空洞から 0.75pt 内側に寄せた領域
        let fillArea = NSRect(x: 4.25, y: 3.75, width: 15, height: 5.5)
        let ratio = CGFloat(min(max(info.percent, 0), 100)) / 100
        let image = NSImage(size: size, flipped: false) { _ in
            outline.draw(in: NSRect(origin: .zero, size: size))
            if ratio > 0 {
                // 1% でも見えるよう最小幅を 1pt にする
                var rect = fillArea
                rect.size.width = max(1, (fillArea.width * ratio).rounded(.toNearestOrAwayFromZero))
                color.setFill()
                NSBezierPath(roundedRect: rect, xRadius: 1.25, yRadius: 1.25).fill()
            }
            if let bolt {
                let b = NSRect(x: fillArea.midX - bolt.size.width / 2, y: (size.height - bolt.size.height) / 2,
                               width: bolt.size.width, height: bolt.size.height)
                // 稲妻の周囲 0.75pt を透明にして、中身の上でも輪郭が分かるようにする（外枠は削らない）
                NSGraphicsContext.saveGraphicsState()
                NSBezierPath(rect: fillArea).addClip()
                for dx in [-0.75, 0, 0.75] {
                    for dy in [-0.75, 0, 0.75] {
                        bolt.draw(in: b.offsetBy(dx: dx, dy: dy), from: .zero, operation: .destinationOut, fraction: 1)
                    }
                }
                NSGraphicsContext.restoreGraphicsState()
                bolt.draw(in: b)
            }
            return true
        }
        image.accessibilityDescription = "バッテリー \(info.percent)%"
        return image
    }
}

// MARK: - pmset 設定の切替（低電力モード・お出かけモード）

/// `pmset -a <setting> 0|1` で設定を切り替える（root 権限が必要）。
/// 初回のみ管理者パスワードを求め、この2コマンドだけをパスワードなしで実行できる
/// sudoers 設定を追加する。以降は `sudo -n` で即時に切り替える。
///   低電力モード:   lowpowermode → /etc/sudoers.d/batterymeter-lowpower
///   お出かけモード: disablesleep → /etc/sudoers.d/batterymeter-odekake
final class PmsetToggle {
    let setting: String
    let sudoersPath: String
    let label: String
    private let queue: DispatchQueue

    init(setting: String, sudoersPath: String, label: String) {
        self.setting = setting
        self.sudoersPath = sudoersPath
        self.label = label
        queue = DispatchQueue(label: "BatteryMeter.pmset.\(setting)")
    }

    /// completion はメインスレッドで呼ばれる。失敗時はエラーメッセージ、成功・キャンセル時は nil
    func set(enabled: Bool, completion: @escaping (String?) -> Void) {
        let value = enabled ? "1" : "0"
        queue.async {
            let ok = Self.run("/usr/bin/sudo", ["-n", "/usr/bin/pmset", "-a", self.setting, value]) == 0
            DispatchQueue.main.async {
                // 許可設定がまだない（または壊れている）場合は、設定の追加と切替を1回の認証で行う。
                // NSAppleScript はメインスレッドで使う
                completion(ok ? nil : self.installSudoersAndSet(value))
            }
        }
    }

    /// お出かけモード（disablesleep）が有効か。`pmset -g` の SleepDisabled 行を読む（root 不要）
    static func isSleepDisabled() -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        process.arguments = ["-g"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return false
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        return text.split(separator: "\n").contains { line in
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            return parts.count >= 2 && parts[0] == "SleepDisabled" && parts[1] == "1"
        }
    }

    @discardableResult
    private static func run(_ path: String, _ args: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        } catch {
            return -1
        }
    }

    private func installSudoersAndSet(_ value: String) -> String? {
        let user = NSUserName()
        // ユーザー名は sudoers・シェルに埋め込むため、想定外の文字を含む場合は中止する
        guard !user.isEmpty, user.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) }) else {
            return "ユーザー名に想定外の文字が含まれているため、自動設定できません。"
        }
        let rule = "\(user) ALL=(root) NOPASSWD: /usr/bin/pmset -a \(setting) 0, /usr/bin/pmset -a \(setting) 1"
        let script = [
            "set -e",
            "tmp=$(/usr/bin/mktemp)",
            "trap '/bin/rm -f \"$tmp\"' EXIT",
            "/usr/bin/printf '%s\\n' '\(rule)' > \"$tmp\"",
            "/usr/sbin/visudo -cf \"$tmp\" >/dev/null",
            "/usr/bin/install -m 0440 -o root -g wheel \"$tmp\" \(sudoersPath)",
            "/usr/bin/pmset -a \(setting) \(value)",
        ].joined(separator: "\n")
        let escaped = script
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let source = "do shell script \"\(escaped)\" with prompt \"BatteryMeter が\(label)を切り替えるための許可設定を追加します（初回のみ）。\" with administrator privileges"
        var errorInfo: NSDictionary?
        _ = NSAppleScript(source: source)?.executeAndReturnError(&errorInfo)
        guard let errorInfo else { return nil }
        if errorInfo[NSAppleScript.errorNumber] as? Int == -128 { return nil } // ユーザーがキャンセル
        return errorInfo[NSAppleScript.errorMessage] as? String ?? "不明なエラー"
    }
}

// MARK: - アプリ本体

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var timer: Timer?
    private var runLoopSource: CFRunLoopSource?
    private let menu = NSMenu()
    private let estimator = CurrentEstimator()
    private var lastInfo: BatteryInfo?
    private var appearanceObservation: NSKeyValueObservation?
    private let lowPower = PmsetToggle(setting: "lowpowermode", sudoersPath: "/etc/sudoers.d/batterymeter-lowpower", label: "低電力モード")
    private let odekake = PmsetToggle(setting: "disablesleep", sudoersPath: "/etc/sudoers.d/batterymeter-odekake", label: "お出かけモード")
    /// お出かけモードの状態。pmset -g の実行はメインスレッドを止めないよう別キューで行い、ここに反映する
    private var sleepDisabled = false
    private let pmsetQueue = DispatchQueue(label: "BatteryMeter.pmset.read")
    private var lastAppearanceName: NSAppearance.Name?

    private static func appearanceName(_ view: NSView) -> NSAppearance.Name? {
        view.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua])
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        // ⌘ドラッグで移動した位置を再起動後も保持する
        statusItem.autosaveName = "BatteryMeter"
        menu.delegate = self
        statusItem.menu = menu

        registerLoginItemOnFirstLaunch()
        update()

        // 電源状態の変化（抜き差し・残量変化）を即時に受け取る
        let context = Unmanaged.passUnretained(self).toOpaque()
        if let source = IOPSNotificationCreateRunLoopSource({ ctx in
            guard let ctx else { return }
            Unmanaged<AppDelegate>.fromOpaque(ctx).takeUnretainedValue().update()
        }, context)?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)
            runLoopSource = source
        }

        // 低電力モードの切替（このアプリ・コントロールセンター・システム設定のいずれから）を即時反映
        NotificationCenter.default.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main) { [weak self] _ in
            self?.update()
        }
        // 低電力モード中は非テンプレート画像のため、メニューバーのライト/ダーク切替時に描き直す。
        // effectiveAppearance の KVO は画像差し替えに伴う再レイアウトでも発火するため、
        // 値が実際に変わったときだけ描き直す（無条件に update() すると無限ループになる）
        lastAppearanceName = statusItem.button.flatMap { Self.appearanceName($0) }
        appearanceObservation = statusItem.button?.observe(\.effectiveAppearance) { [weak self] button, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                let name = Self.appearanceName(button)
                guard name != self.lastAppearanceName else { return }
                self.lastAppearanceName = name
                self.update()
            }
        }

        // 残り時間の推定値は通知なしで変わるため定期更新も行う。
        // お出かけモードはターミナル（odekake）やスマホからも切り替わるため、同じ間隔で読み直す
        refreshSleepDisabled()
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            self?.refreshSleepDisabled()
            self?.update()
        }
    }

    private func refreshSleepDisabled() {
        pmsetQueue.async { [weak self] in
            let value = PmsetToggle.isSleepDisabled()
            DispatchQueue.main.async {
                guard let self, value != self.sleepDisabled else { return }
                self.sleepDisabled = value
                self.update()
            }
        }
    }

    private func update() {
        guard let button = statusItem.button else { return }
        lastInfo = BatteryInfo.current(estimator: estimator)
        lastInfo?.sleepDisabled = sleepDisabled
        if let info = lastInfo {
            button.image = StatusImageRenderer.render(info)
            button.title = ""
            let lowPowerLine = info.lowPowerMode ? ["低電力モード：オン"] : []
            let odekakeLine = info.sleepDisabled ? ["お出かけモード：オン（フタを閉じてもスリープしません）"] : []
            button.toolTip = (["残量：\(info.percent)%"] + info.detailLines + lowPowerLine + odekakeLine).joined(separator: "\n")
        } else {
            button.image = nil
            button.title = "電池なし"
        }
    }

    // MARK: メニュー

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        if let info = lastInfo {
            menu.addItem(disabledItem("残量：\(info.percent)%"))
            info.detailLines.forEach { menu.addItem(disabledItem($0)) }
        } else {
            menu.addItem(disabledItem("内蔵バッテリーが見つかりません"))
        }
        menu.addItem(.separator())

        let lowPowerItem = NSMenuItem(title: "低電力モード", action: #selector(toggleLowPowerMode), keyEquivalent: "")
        lowPowerItem.target = self
        lowPowerItem.state = ProcessInfo.processInfo.isLowPowerModeEnabled ? .on : .off
        menu.addItem(lowPowerItem)

        let odekakeItem = NSMenuItem(title: "お出かけモード（フタを閉じてもスリープしない）", action: #selector(toggleOdekake), keyEquivalent: "")
        odekakeItem.target = self
        odekakeItem.state = sleepDisabled ? .on : .off
        menu.addItem(odekakeItem)

        let settings = NSMenuItem(title: "バッテリー設定を開く…", action: #selector(openBatterySettings), keyEquivalent: "")
        settings.target = self
        menu.addItem(settings)

        let login = NSMenuItem(title: "ログイン時に起動", action: #selector(toggleLoginItem), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)

        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "終了", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    private func disabledItem(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    @objc private func openBatterySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Battery-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func toggleLowPowerMode() {
        toggle(lowPower, enable: !ProcessInfo.processInfo.isLowPowerModeEnabled)
    }

    @objc private func toggleOdekake() {
        toggle(odekake, enable: !sleepDisabled)
    }

    private func toggle(_ target: PmsetToggle, enable: Bool) {
        target.set(enabled: enable) { [weak self] error in
            if let error {
                NSLog("BatteryMeter: \(target.setting) toggle failed: \(error)")
                let alert = NSAlert()
                alert.messageText = "\(target.label)を切り替えられませんでした"
                alert.informativeText = error
                NSApp.activate(ignoringOtherApps: true)
                alert.runModal()
            }
            self?.refreshSleepDisabled()
            self?.update()
        }
    }

    @objc private func toggleLoginItem() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            NSLog("BatteryMeter: login item toggle failed: \(error)")
        }
    }

    private func registerLoginItemOnFirstLaunch() {
        let key = "didRegisterLoginItem"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        do {
            try SMAppService.mainApp.register()
            UserDefaults.standard.set(true, forKey: key)
        } catch {
            NSLog("BatteryMeter: login item register failed: \(error)")
        }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
