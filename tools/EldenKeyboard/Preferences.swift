import Carbon
// SPDX-License-Identifier: BSD-2-Clause-Patent
import SwiftUI

/// Explicit preference suite so standalone `.app` and bare `Contents/Helpers/elden-kbd-worker`
/// share identical user settings (layout, T9, shortcuts, AutoShowOnFocus) without loss.
let kEldenKeyboardSuiteName = "org.elden.EldenKeyboard"
let kEldenKeyboardDefaults: UserDefaults = UserDefaults(suiteName: kEldenKeyboardSuiteName) ?? .standard

enum TypingMode: String, Codable, CaseIterable {
    case system = "系统"
    case pinyin = "中文"
    case english = "英文"

    // Language alone does not identify the physical ANSI punctuation keys.
    static func usesUSKeys(_ id: String) -> Bool {
        ["com.apple.keylayout.abc", "com.apple.keylayout.us"].contains(id.lowercased())
    }

    static func resolve(id: String, language: String) -> Self {
        let name = id.lowercased()
        if name.contains("pinyin") || name.hasSuffix(".itabc") { return .pinyin }
        if name.hasPrefix("com.apple.keylayout.") &&
            (language.hasPrefix("en") || usesUSKeys(name)) {
            return .english
        }
        return .system
    }
}
enum Board: String, Codable, CaseIterable {
    case full = "完整键盘"
    case touch = "触屏全拼"
    case nine = "九宫格"
    case split = "双拇指分体键盘"
    case digits = "数字"
    case symbols = "符号"
}
enum KeyboardTransparency {
    static let key = "Transparency"
    static let range = 0.0...85.0

    static func clamp(_ percent: Double) -> Double {
        min(range.upperBound, max(range.lowerBound, percent))
    }

    static func opacity(_ percent: Double) -> CGFloat {
        (100 - clamp(percent)) / 100
    }
}

struct Shortcut: Codable, Identifiable, Equatable {
    var id = UUID().uuidString
    var name = ""
    var key = "S"
    var command = true, shift = false, option = false, control = false
    var hold: Bool?
    var isHold: Bool { hold == true }
    var isVoice: Bool { id == Self.voice.id }
    static let voice = Shortcut(id: "豆包语音", name: "语音", key: "Z", command: false, control: true, hold: true)
    static let starters = [
        Shortcut(name: "复制", key: "C"), Shortcut(name: "粘贴", key: "V"), Shortcut(name: "剪切", key: "X"),
        Shortcut(name: "全选", key: "A"), Shortcut(name: "撤销", key: "Z"), Shortcut(name: "重做", key: "Z", shift: true),
        Shortcut(name: "查找", key: "F"), Shortcut(name: "保存", key: "S"), Shortcut(name: "切换应用", key: "Tab"),
        Shortcut(name: "新建标签", key: "T"), Shortcut(name: "关闭标签", key: "W"), Shortcut(name: "截取选区", key: "4", shift: true)
    ]
    var flags: CGEventFlags {
        var f = CGEventFlags()
        if command { f.insert(.maskCommand) }
        if shift { f.insert(.maskShift) }
        if option { f.insert(.maskAlternate) }
        if control { f.insert(.maskControl) }
        return f
    }
    var description: String {
        (control ? "⌃" : "") + (option ? "⌥" : "") + (shift ? "⇧" : "") + (command ? "⌘" : "") + key
    }
}

struct Preferences: Codable, Equatable {
    static let legacyTools = [
        "模式", "键盘", "表情", "选择", "复制", "粘贴", "全选", "撤销", "尺寸", "声音", "振动", "Fn", "关闭标签", "剪切", "重做", "简繁", "滑行", "设置",
    ]
    static let tools = legacyTools.filter { $0 != "键盘" }
    var order = tools
    static let oldHidden: Set<String> = ["剪切", "重做", "简繁", "滑行"]
    var hidden = oldHidden.union(["设置", "声音", "振动", "尺寸", "Fn"])
    var shortcuts = [Shortcut]()
    var voice: Shortcut?
    var localVoice: Bool?
    var speechLanguage: String?
    var voiceShortcut: Shortcut { localVoice == true ? .voice : voice ?? .voice }
    var voiceButtonTitle: String { voiceShortcut.isHold ? "按住说" : "语音" }
    private var addedStarters: Bool?

    // Voice is pinned outside the scrollable toolbar.
    subscript(showsTool id: String) -> Bool {
        get { !hidden.contains(id) }
        set {
            if newValue { hidden.remove(id) } else { hidden.insert(id) }
        }
    }

    mutating func migrateToolbar() {
        order.removeAll { $0 == "键盘" }
        hidden.remove("键盘")
        hidden.remove(Board.nine.rawValue)
    }

    mutating func selectLayout(_ layout: Board, splitInput: Board? = nil) {
        if layout == .digits || layout == .symbols {
            selectPage(layout)
            return
        }
        board = layout
        if layout == .split, let splitInput { selectPage(splitInput) }
    }

    mutating func addStarterKeys() {
        guard addedStarters != true else { return }
        let existing = Set(shortcuts.map(\.description))
        shortcuts += Shortcut.starters.filter { !existing.contains($0.description) }
        addedStarters = true
    }

    mutating func saveShortcut(_ item: Shortcut) {
        if item.isVoice { voice = item }
        else if let i = shortcuts.firstIndex(where: { $0.id == item.id }) { shortcuts[i] = item }
        else {
            shortcuts.insert(item, at: 0)
            order.insert(item.id, at: 0)
        }
    }

    mutating func removeShortcut(_ id: String) {
        order.removeAll { $0 == id }
        hidden.remove(id)
        shortcuts.removeAll { $0.id == id }
    }
    // Split is a layout. Its keys change pages without changing the layout picker.
    private var splitInput: Board?
    private var splitPage: Board?
    var split: Bool { board == .split }
    var activeLetters: Board { split ? (splitInput == .nine ? .nine : .touch) : letters }
    var activeBoard: Board { split ? (splitPage ?? activeLetters) : board }

    mutating func selectPage(_ page: Board) {
        guard split else { board = page; return }
        switch page {
        case .touch, .nine:
            splitInput = page
            splitPage = nil
        case .digits, .symbols:
            splitPage = page
        case .full, .split:
            board = page
        }
    }

    var letters = Board.full
    // Optional so existing Typing.v2 preferences decode without a migration.
    private var lastQwerty: Board?
    var qwerty: Board { (letters == .touch || (letters == .nine && lastQwerty == .touch)) ? .touch : .full }
    var board = Board.full {
        didSet {
            splitPage = nil
            if board == .nine && (letters == .touch || letters == .full) { lastQwerty = letters }
            if board == .touch || board == .full || board == .nine { letters = board }
        }
    }
    var traditional = false, punctuation = true, glide = true, autoSpace = true
    var builtinPinyin: Bool?
    var usesBuiltinPinyin: Bool { builtinPinyin == true }
    var numberRow = false, spaceCursor = true, alternate = true
    var delay = 0.38
    var fuzzy = Set<String>()
    var sounds = kEldenKeyboardDefaults.object(forKey: "KeySounds") as? Bool ?? true
    var haptics = kEldenKeyboardDefaults.object(forKey: "KeyHaptics") as? Bool ?? true
    var auto = kEldenKeyboardDefaults.object(forKey: "AutoShowOnFocus") as? Bool ?? true
    // Keep number/symbol pages distinct for each originating keyboard.
    var geometryBase: String { (split ? "split." : "single.") + activeLetters.rawValue }
    var geometryLayout: String {
        let page = activeBoard == .digits || activeBoard == .symbols ? "." + activeBoard.rawValue : ""
        return geometryBase + page
    }

    // New number/symbol pages inherit the sizing constraints of their source.
    var usesNineSize: Bool {
        activeBoard == .nine || ((activeBoard == .digits || activeBoard == .symbols) && activeLetters == .nine)
    }
    var supportsGlide: Bool { activeBoard == .full || activeBoard == .touch }
}

@MainActor final class KeyboardState: ObservableObject {
    private static func loadPreferences() -> Preferences {
        var p = savedPreferences()
        p.migrateToolbar()
        p.addStarterKeys()
        return p
    }
    private static func savedPreferences() -> Preferences {
        let defaults = kEldenKeyboardDefaults
        if let data = defaults.data(forKey: "Typing.v2"),
           let prefs = try? JSONDecoder().decode(Preferences.self, from: data) { return prefs }
        guard let data = defaults.data(forKey: "Typing.v1"),
              var old = try? JSONDecoder().decode(Preferences.self, from: data) else { return Preferences() }
        // Move only the unchanged default toolbar. Preserve a user's pinned actions.
        if old.order == Preferences.legacyTools && old.hidden == Preferences.oldHidden {
            old.hidden = Preferences().hidden
        }
        return old
    }
    // A preview has its own output and does not persist layout changes.
    @Published var previewText: String?
    @Published var shortcutNotice: String?
    @Published var packSnapshot: KeyboardPackSnapshot = KeyboardPackRegistry.loadSnapshot()
    private var lastAppliedLayoutSlotId: String? = nil
    @Published var activeCustomLayoutId: String? = nil {
        didSet {
            if oldValue != activeCustomLayoutId {
                customLayoutChanged?()
            }
        }
    }
    var themeChanged: ((LoadedTheme) -> Void)?
    var geometryChanged: (() -> Void)?
    var geometryLayout: String {
        if secure { return prefs.split ? "split.secure" : "single." + Board.full.rawValue }
        if let id = activeCustomLayoutId, !prefs.split { return "custom." + id }
        return prefs.geometryLayout
    }
    var customLayoutChanged: (() -> Void)?
    var contentPacksChanged: ((KeyboardPackSnapshot) -> Void)?
    private var lastAppliedLexiconId: String = KeyboardLexiconPackSpec.defaultId
    private var lastAppliedSymbolsId: String = KeyboardSymbolsPackSpec.defaultId
    var activeTheme: LoadedTheme { packSnapshot.activeTheme }
    var activeCustomLayout: KeyboardLayoutSpec? {
        guard !secure, let cid = activeCustomLayoutId else { return nil }
        return packSnapshot.customGridLayouts().first(where: { $0.id == cid })?.spec
    }
    // A single value follows the keyboard across layouts, including panel rebuilds.
    @Published var transparency = KeyboardTransparency.clamp(
        UserDefaults.standard.object(forKey: KeyboardTransparency.key) as? Double
            ?? kEldenKeyboardDefaults.object(forKey: KeyboardTransparency.key) as? Double
            ?? 0
    ) {
        didSet {
            if previewText == nil {
                UserDefaults.standard.set(transparency, forKey: KeyboardTransparency.key)
                kEldenKeyboardDefaults.set(transparency, forKey: KeyboardTransparency.key)
            }
            refreshOpacity?(transparency)
        }
    }
    var refreshOpacity: ((Double) -> Void)?
    @Published var settingsTab = 0
    @Published var editing: Shortcut?
    let shortcutPress = ShortcutPress()
    var shortcutDown: ((Shortcut, ShortcutPress.Owner?) -> Void)?
    var showPad: ((Bool) -> Void)?
    @Published var spellings = [String]()
    @Published var spelling: String?
    var filterSpelling: ((String?) -> Void)?
    enum Strip { case normal, more }
    @Published var strip = Strip.normal
    @Published var manuallyShown = false
    private(set) var symbolsFromDigits = false
    @Published var prefs = KeyboardState.loadPreferences() {
        didSet {
            // Capture both layout-menu and key transitions before rebuilding the canvas.
            if prefs.activeBoard != oldValue.activeBoard {
                symbolsFromDigits = oldValue.activeBoard == .digits && prefs.activeBoard == .symbols
            }
            defer { changed?(oldValue) }
            guard previewText == nil else { return }
            let defaults = kEldenKeyboardDefaults
            defaults.set(try? JSONEncoder().encode(prefs), forKey: "Typing.v2")
            defaults.set(prefs.auto, forKey: "AutoShowOnFocus")
            defaults.set(prefs.sounds, forKey: "KeySounds")
            defaults.set(prefs.haptics, forKey: "KeyHaptics")
        }
    }
    @Published var raw = ""
    private(set) var nineKeyOwner: pid_t?
    @Published private(set) var restartDigits = false
    @Published var choices = [Suggestion]()
    @Published var page = 0
    @Published var panel = "" {
        didSet { if oldValue != panel { showPad?(panel == "快捷键") } }
    }
    @Published var secure = false
    @Published var needsAccess = false
    @Published var commitHint: String?
    @Published var fn = false
    @Published var size = ""
    @Published var loading = true
    @Published var restarting = false
    var keys = [String: CGKeyCode]()
    var changed: ((Preferences) -> Void)?
    var action: ((String) -> Void)?
    var pick: ((Int) -> Void)?
    @Published var sourceMode = TypingMode.system
    @Published var sourceName = "系统"
    var mode: TypingMode {
        if secure { return .system }
        if board == .nine || (previewText != nil && board == .full) { return .pinyin }
        if sourceMode == .pinyin && !prefs.usesBuiltinPinyin && !packSnapshot.hasCustomImeProvider { return .system }
        return sourceMode
    }
    var usesNineSize: Bool { !secure && prefs.usesNineSize }
    var showsNumberPad: Bool { board == .digits && prefs.activeLetters == .nine && panel.isEmpty }
    var showsLayoutSwitch: Bool {
        !secure && strip == .normal && raw.isEmpty && panel.isEmpty
    }
    var canGlide: Bool { mode != .system && prefs.supportsGlide }
    var badge: String {
        if board == .nine || (previewText != nil && board == .full) { return prefs.traditional ? "繁" : "中" }
        switch sourceMode {
        case .english: return "EN"
        case .pinyin: return prefs.traditional ? "繁" : "中"
        case .system: return String(sourceName.prefix(3))
        }
    }
    var board: Board { secure ? .full : prefs.activeBoard }
    // The single-window T9 preview needs its own output area and exit button.
    var layouts: [Board] {
        packSnapshot.enabledBoards(includeSplit: previewText == nil)
    }

    func reloadPacks() {
        let snap = KeyboardPackRegistry.loadSnapshot()
        packSnapshot = snap
        if let cid = activeCustomLayoutId,
           !snap.customGridLayouts().contains(where: { $0.id == cid }) {
            activeCustomLayoutId = nil
        }
        let allowedBoards = snap.enabledBoards(includeSplit: previewText == nil)
        if !allowedBoards.contains(prefs.board), let fallback = allowedBoards.first {
            prefs.board = fallback
        }
        if let layoutSlotId = snap.activeLayoutId, layoutSlotId != lastAppliedLayoutSlotId {
            lastAppliedLayoutSlotId = layoutSlotId
            if let layout = snap.layouts.first(where: { $0.id == layoutSlotId }) {
                if layout.spec.isCustomGrid {
                    activeCustomLayoutId = layout.id
                    if prefs.board != .full { prefs.selectLayout(.full) }
                } else if let firstRaw = layout.spec.mappedBoards?.first,
                          let targetBoard = Board(rawValue: firstRaw) {
                    activeCustomLayoutId = nil
                    prefs.board = targetBoard
                }
            }
        } else if snap.activeLayoutId == nil {
            lastAppliedLayoutSlotId = nil
        }
        let lexChanged = snap.activeLexiconId != lastAppliedLexiconId
        let symChanged = snap.activeSymbolsId != lastAppliedSymbolsId
        lastAppliedLexiconId = snap.activeLexiconId
        lastAppliedSymbolsId = snap.activeSymbolsId
        if lexChanged || symChanged {
            contentPacksChanged?(snap)
        }
        themeChanged?(snap.activeTheme)
    }

    var packShortcuts: [Shortcut] {
        guard !packSnapshot.safeMode,
              let items = packSnapshot.activeShortcutsPack?.spec.shortcuts,
              !items.isEmpty else {
            return []
        }
        return items.enumerated().map { idx, item in
            Shortcut(
                id: "pack:\(packSnapshot.activeShortcutsId):\(idx)",
                name: item.name,
                key: item.key,
                command: item.command ?? false,
                shift: item.shift ?? false,
                option: item.option ?? false,
                control: item.control ?? false,
                hold: item.hold
            )
        }
    }

    func selectTheme(_ themeId: String) {
        if previewText == nil {
            KeyboardPackRegistry.saveActiveTheme(themeId, postNotification: true)
        }
        let snap = KeyboardPackRegistry.loadSnapshot()
        let updated = KeyboardPackSnapshot(
            themes: snap.themes,
            layouts: snap.layouts,
            activeThemeId: snap.themes.contains(where: { $0.id == themeId }) ? themeId : KeyboardThemeSpec.defaultGlassId,
            enabledLayoutIds: snap.enabledLayoutIds,
            safeMode: snap.safeMode,
            activeLayoutId: snap.activeLayoutId,
            lexiconPacks: snap.lexiconPacks,
            symbolPacks: snap.symbolPacks,
            shortcutPacks: snap.shortcutPacks,
            activeLexiconId: snap.activeLexiconId,
            activeSymbolsId: snap.activeSymbolsId,
            activeShortcutsId: snap.activeShortcutsId,
            activeImeProviderId: snap.activeImeProviderId,
            activeVoiceProviderId: snap.activeVoiceProviderId
        )
        packSnapshot = updated
        themeChanged?(updated.activeTheme)
    }

    @discardableResult
    func setLayoutPackEnabled(_ layoutId: String, enabled: Bool) -> Bool {
        var ids = packSnapshot.enabledLayoutIds
        if enabled {
            if !ids.contains(layoutId) { ids.append(layoutId) }
        } else {
            guard ids.count > 1 || !ids.contains(layoutId) else { return false }
            ids.removeAll { $0 == layoutId }
        }
        let finalIds: [String]
        if previewText == nil {
            finalIds = KeyboardPackRegistry.saveEnabledLayouts(ids, postNotification: false)
        } else {
            finalIds = ids.isEmpty ? [KeyboardLayoutSpec.defaultFullId] : ids
        }
        let updated = KeyboardPackSnapshot(
            themes: packSnapshot.themes,
            layouts: packSnapshot.layouts,
            activeThemeId: packSnapshot.activeThemeId,
            enabledLayoutIds: finalIds,
            safeMode: packSnapshot.safeMode,
            activeLayoutId: packSnapshot.activeLayoutId,
            lexiconPacks: packSnapshot.lexiconPacks,
            symbolPacks: packSnapshot.symbolPacks,
            shortcutPacks: packSnapshot.shortcutPacks,
            activeLexiconId: packSnapshot.activeLexiconId,
            activeSymbolsId: packSnapshot.activeSymbolsId,
            activeShortcutsId: packSnapshot.activeShortcutsId,
            activeImeProviderId: packSnapshot.activeImeProviderId,
            activeVoiceProviderId: packSnapshot.activeVoiceProviderId
        )
        packSnapshot = updated
        if let cid = activeCustomLayoutId,
           !updated.customGridLayouts().contains(where: { $0.id == cid }) {
            activeCustomLayoutId = nil
        }
        let allowedBoards = updated.enabledBoards(includeSplit: previewText == nil)
        if !allowedBoards.contains(prefs.board), let fallback = allowedBoards.first {
            prefs.board = fallback
        }
        return true
    }

    func resetPacksToDefault() {
        if previewText == nil {
            KeyboardPackRegistry.resetKeyboardPacksToDefault(postNotification: false)
        }
        activeCustomLayoutId = nil
        reloadPacks()
    }
    @Published private(set) var pageSize = 5
    func updatePageSize(for width: CGFloat) {
        let count = width < 420 ? 2 : width < 610 ? 3 : width < 710 ? 4 : 5
        if count != pageSize {
            page = page * pageSize / count
            pageSize = count
        }
    }
    // A key-up can arrive before the asynchronous focus probe sees the new app.
    func appendDigit(_ digit: Int, owner: pid_t?, lexicon: Lexicon?) {
        guard board == .nine, (2...9).contains(digit) else { return }
        if owner != nineKeyOwner || restartDigits { clear() }
        guard raw.count < 30 else { return }
        nineKeyOwner = owner
        raw += String(digit)
        refreshDigits(lexicon: lexicon)
    }

    func refreshDigits(lexicon: Lexicon?, spelling: String? = nil) {
        page = 0
        commitHint = nil
        self.spelling = spelling
        spellings = lexicon?.spellings(for: raw) ?? []
        choices = lexicon?.lookupDigits(raw, spelling: spelling, traditional: prefs.traditional) ?? []
        restartDigits = !raw.isEmpty && choices.isEmpty && spellings.isEmpty
            && lexicon?.canContinueDigits(raw) == false
        if raw.isEmpty { nineKeyOwner = nil }
    }

    func focusChanged(to pid: pid_t, attaching: Bool) {
        if attaching && board == .nine && nineKeyOwner == pid { return }
        clear()
    }

    func clear() {
        nineKeyOwner = nil
        if restartDigits { restartDigits = false }
        if commitHint != nil { commitHint = nil }
        if !spellings.isEmpty { spellings = [] }
        if spelling != nil { spelling = nil }
        if !raw.isEmpty { raw = "" }
        if !choices.isEmpty { choices = [] }
        if page != 0 { page = 0 }
    }
}

// Both presentations share one pinned menu. The two split choices still use
// the same default layout and remember their own input mode.
struct LayoutMenu: View {
    @ObservedObject var model: KeyboardState

    private func option(_ title: String, _ board: Board, input: Board? = nil) -> some View {
        let selected = model.activeCustomLayoutId == nil && (board == .split
            ? model.prefs.split && input == model.prefs.activeBoard
            : model.prefs.activeBoard == board && (!model.prefs.split || board == .digits || board == .symbols))
        return Button {
            model.activeCustomLayoutId = nil
            model.prefs.selectLayout(board, splitInput: input)
        } label: {
            if selected { Label(title, systemImage: "checkmark") }
            else { Text(title) }
        }
    }

    var body: some View {
        Menu("布局") {
            ForEach(model.layouts, id: \.self) { board in
                if board == .split {
                    option("分体全拼", .split, input: .touch)
                    option("分体九键", .split, input: .nine)
                } else {
                    option(board.rawValue, board)
                }
            }
            let customLayouts = model.packSnapshot.customGridLayouts()
            if !customLayouts.isEmpty {
                Divider()
                ForEach(customLayouts) { layout in
                    Button {
                        model.activeCustomLayoutId = layout.id
                        model.prefs.selectLayout(.full)
                    } label: {
                        if model.activeCustomLayoutId == layout.id {
                            Label(layout.spec.name, systemImage: "checkmark")
                        } else {
                            Text(layout.spec.name)
                        }
                    }
                }
            }
        }
        .menuStyle(.borderlessButton)
        .font(.system(size: 14, weight: .medium))
        .frame(width: 60, height: 34)
        .contentShape(Rectangle())
        .help("切换键盘布局")
    }
}

struct TopStrip: View {
    @ObservedObject var model: KeyboardState
    @Environment(\.accessibilityReduceMotion) var reduce
    @Environment(\.colorScheme) private var colorScheme
    // The nine-key panel has its own neutral background inside the glass.
    // Its toolbar must follow that background rather than the window behind it.
    private var ink: Color {
        guard model.usesNineSize else { return .primary }
        return Color(white: colorScheme == .dark ? 0.95 : 0.10)
    }
    private var toolBackground: Color { model.usesNineSize ? .clear : .primary.opacity(0.055) }
    let icons = [
        "表情": "face.smiling", "选择": "selection.pin.in.out", "复制": "doc.on.doc",
        "粘贴": "doc.on.clipboard", "全选": "text.badge.checkmark", "撤销": "arrow.uturn.backward",
        "重做": "arrow.uturn.forward", "关闭标签": "xmark.rectangle", "剪切": "scissors", "滑行": "scribble", "设置": "gearshape",
        "收起": "keyboard.chevron.compact.down", "授权": "lock.open", "取消": "xmark.circle", "声音": "speaker.wave.2",
        "振动": "waveform",
    ]
    @ViewBuilder func tool(_ id: String) -> some View {
        let p = model.prefs
        let title = (id == "模式"
                ? model.badge
                : id == "尺寸" ? model.size : id == "简繁" ? (p.traditional ? "繁" : "简") : id)
        let active =
            model.panel == id || (id == "Fn" && model.fn) || (id == "滑行" && p.glide && model.canGlide)
            || (id == "声音" && p.sounds) || (id == "振动" && p.haptics)
        if let item = p.shortcuts.first(where: { $0.id == id }) {
            ShortcutButton(model: model, shortcut: item) {
                Text(item.name).font(.system(size: 14, weight: .medium)).padding(.horizontal, 5)
                    .frame(minWidth: 36, minHeight: 32)
            }
        } else {
            Button {
                model.action?(id)
            } label: {
                Group {
                    if let symbol = icons[id] {
                        Image(systemName: symbol).font(.system(size: 16, weight: .medium))
                    } else {
                        Text(title).font(.system(size: 14, weight: .medium)).lineLimit(1).padding(.horizontal, 5)
                    }
                }
                .frame(minWidth: 36, minHeight: 32)
                .foregroundStyle(active || id == "授权" ? Color.accentColor : ink)
                .background(active ? Color.accentColor.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 9))
                .contentShape(Rectangle())
            }.help(id == "模式" ? "切换系统输入源 · " + model.sourceName : id).accessibilityLabel(title)
                .disabled(
                    (id == "滑行" && !model.canGlide) || (id == "简繁" && model.mode != .pinyin)
                        || (id == "Fn" && model.board != .full))
        }
    }
    var body: some View {
        HStack(spacing: 4) {
            if !model.secure && model.panel != "快捷键" && model.previewText == nil && !(model.usesNineSize && !model.raw.isEmpty) {
                Button {
                    model.strip = model.strip == .normal ? .more : .normal
                } label: {
                    Image(systemName: model.strip == .normal ? "ellipsis" : "chevron.backward")
                        .font(.system(size: 16, weight: .semibold))
                        .frame(width: 36, height: 34).contentShape(Rectangle())
                }.help(model.strip == .normal ? "更多" : "返回")
                Divider().frame(height: 18)
            }
            if model.showsLayoutSwitch {
                LayoutMenu(model: model)
                if model.prefs[showsTool: Shortcut.voice.id] {
                    ShortcutButton(model: model, shortcut: model.prefs.voiceShortcut) {
                        HStack(spacing: 3) {
                            if !model.usesNineSize { Image(systemName: "mic.fill") }
                            Text(model.prefs.voiceButtonTitle)
                        }.font(.system(size: 13, weight: .medium))
                            .frame(width: 62, height: 32)
                            .background(toolBackground, in: RoundedRectangle(cornerRadius: 9))
                    }
                }
                Button { model.action?("快捷键") } label: {
                    Text("快捷键").font(.system(size: 13, weight: .medium))
                        .frame(width: 50, height: 32)
                        .background(toolBackground, in: RoundedRectangle(cornerRadius: 9))
                        .contentShape(Rectangle())
                }.help("打开组合快捷键")
            }
            if model.secure {
                Image(systemName: "lock.fill").foregroundStyle(.secondary)
                Text("安全输入")
                Spacer()
                tool("尺寸")
            } else if model.panel == "快捷键" {
                Button { model.action?("返回") } label: {
                    Label("返回", systemImage: "chevron.backward").frame(minHeight: 34)
                }
                Spacer(minLength: 2)
                Text(model.shortcutNotice ?? "快捷键").font(.headline).lineLimit(1).minimumScaleFactor(0.75)
                Spacer(minLength: 2)
                Button("添加") { model.action?("添加快捷键") }.frame(minWidth: 42, minHeight: 34)
                Button("配置") { model.action?("配置快捷键") }.frame(minWidth: 42, minHeight: 34)
            } else if model.strip == .more {
                Button { model.action?("设置") } label: {
                    Label("设置", systemImage: "gearshape").frame(height: 34).padding(.horizontal, 8)
                        .contentShape(Rectangle())
                }
                Divider().frame(height: 18)
                tool("尺寸")
                tool("声音")
                tool("振动")
                if !model.usesNineSize { tool("Fn") }
                Spacer(minLength: 0)
            } else if !model.raw.isEmpty {
                if let hint = model.commitHint {
                    Text(hint).font(.caption).lineLimit(2).frame(width: 80)
                } else if model.board == .nine {
                    Menu(model.spelling ?? model.spellings.first ?? "拼音") {
                        Button("全部读音") { model.filterSpelling?(nil) }
                        ForEach(model.spellings, id: \.self) { reading in
                            Button(reading) { model.filterSpelling?(reading) }
                        }
                        Divider()
                        Button("输入原始数字") { model.action?("原文") }
                    }.menuStyle(.borderlessButton).frame(width: 80, height: 34).help("按读音选字")
                } else {
                    Button(model.raw) { model.action?("原文") }.foregroundStyle(Color.accentColor)
                        .lineLimit(1).truncationMode(.head).frame(maxWidth: 120).help("输入原文")
                }
                Divider().frame(height: 20)
                if model.loading {
                    ProgressView().controlSize(.small)
                } else if model.choices.isEmpty {
                    Text(model.restartDigits ? "请重输或退格" : "继续拼写").foregroundStyle(.secondary)
                }
                ForEach(0..<model.pageSize, id: \.self) { n in
                    let i = model.page * model.pageSize + n
                    if model.choices.indices.contains(i) {
                        Button {
                            model.pick?(i)
                        } label: {
                            HStack(spacing: 3) {
                                if model.board != .nine {
                                    Text(String(n + 1)).font(.caption2).foregroundStyle(.secondary)
                                }
                                Text(model.choices[i].text).truncationMode(.middle).font(
                                    .system(size: 17, weight: n == 0 ? .semibold : .regular)
                                ).lineLimit(1).minimumScaleFactor(0.65)
                            }.padding(.horizontal, 5).frame(minWidth: 38, minHeight: 32)
                                .background(
                                    n == 0 ? Color.accentColor.opacity(0.14) : .clear,
                                    in: RoundedRectangle(cornerRadius: 9)
                                )
                                .contentShape(Rectangle())
                        }
                    }
                }
                Spacer(minLength: 0)
                Button {
                    model.page -= 1
                } label: {
                    Image(systemName: "chevron.left").frame(width: 30, height: 32)
                }.disabled(model.page == 0)
                Button {
                    model.page += 1
                } label: {
                    Image(systemName: "chevron.right").frame(width: 30, height: 32)
                }.disabled((model.page + 1) * model.pageSize >= model.choices.count)
                // The nine-key pad already has a dedicated cancel key.
                if model.board != .nine { tool("取消") }
            } else if model.showsLayoutSwitch, let notice = model.shortcutNotice {
                Text(notice).font(.system(size: 12)).foregroundStyle(.secondary)
                    .lineLimit(2).minimumScaleFactor(0.8).frame(maxWidth: .infinity)
            } else if model.previewText != nil {
                Spacer()
                Text(previewHint)
                    .foregroundStyle(model.usesNineSize ? ink : Color.secondary).lineLimit(1).minimumScaleFactor(0.8)
            } else {
                if model.needsAccess { tool("授权") }
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(model.prefs.order.filter { model.prefs[showsTool: $0] }, id: \.self) { id in
                            tool(id)
                        }
                    }.fixedSize()
                }.frame(height: 34)
            }
            Divider().frame(height: 18)
            if model.previewText == nil {
                tool("收起")
            } else {
                Button { model.action?("退出试打") } label: {
                    Text("退出").frame(width: 40, height: 32).contentShape(Rectangle())
                }.help("退出试打").accessibilityLabel("退出试打")
            }
        }.buttonStyle(.plain).foregroundStyle(ink).padding(.horizontal, 6)
            .animation(reduce ? nil : .easeOut(duration: 0.13), value: model.raw.isEmpty)
            .animation(reduce ? nil : .easeOut(duration: 0.13), value: model.strip)
    }

    private var previewHint: String {
        if model.showsNumberPad { return model.pageSize == 2 ? "数字" : "数字键盘" }
        if model.board == .nine { return model.pageSize == 2 ? "试打" : "64426 → 你好" }
        if model.board == .full { return "nihao → 你好" }
        return "点「返回」回到键盘"
    }
}

struct KeyboardSettings: View {
    @ObservedObject var model: KeyboardState

    private func toolbarToggle(_ id: String, title: String? = nil) -> some View {
        Toggle(title ?? id, isOn: $model.prefs[showsTool: id]).toggleStyle(.checkbox)
    }

    var body: some View {
        VStack(spacing: 0) {
            if model.previewText == nil {
                Picker("设置", selection: $model.settingsTab) {
                    Text("键盘").tag(0)
                    Text("书写").tag(1)
                    Text("中文").tag(2)
                    Text("快捷栏").tag(3)
                    Text("快捷键").tag(4)
                }.labelsHidden().pickerStyle(.segmented).frame(width: 420).padding()
            } else {
                Text("试打配置 · 仅本次预览有效").padding()
            }
            Form {
                switch model.settingsTab {
                case 0:
                    Section("输入") {
                        LabeledContent("系统输入源") {
                            Button(model.sourceName) { model.action?("模式") }.help("切换系统输入源")
                        }
                        Picker("默认布局", selection: $model.prefs.board) {
                            ForEach(model.layouts, id: \.self) { Text($0.rawValue) }
                        }
                        Toggle("关闭键盘透明度（实体不透明）", isOn: Binding(
                            get: { model.transparency == 0 },
                            set: { model.transparency = $0 ? 0 : 25 }
                        ))
                        Slider(value: $model.transparency, in: KeyboardTransparency.range, step: 1) {
                            if model.transparency == 0 {
                                Text("键盘透明度 已关闭（0%）").monospacedDigit()
                            } else {
                                Text("键盘透明度 \(Int(model.transparency.rounded()))%").monospacedDigit()
                            }
                        }
                        .accessibilityValue("\(Int(model.transparency.rounded()))%")
                        Toggle("触屏全拼显示数字行", isOn: $model.prefs.numberRow).disabled(model.board != .touch)
                        Toggle("聚焦输入框时自动显示", isOn: $model.prefs.auto)
                        HStack {
                            Button("打开系统与App保护覆盖设置…") { model.action?("授权") }
                            Spacer()
                            Button(model.restarting ? "正在重启…" : "重启输入法", systemImage: "arrow.clockwise") {
                                model.action?("重启输入法")
                            }
                            .disabled(model.restarting)
                            .help("重新启动触控键盘并检查系统与App保护覆盖权限，保留当前设置")
                        }
                        Text("拖动键盘四角调节宽高，拖动键盘外侧的横条移动。内置文字和表情上屏需系统与App保护覆盖权限，外接键盘始终使用系统输入源。").foregroundStyle(.secondary)
                    }
                    Section("外观皮肤与布局包") {
                        Picker("键盘皮肤", selection: Binding(
                            get: { model.packSnapshot.activeThemeId },
                            set: { model.selectTheme($0) }
                        )) {
                            ForEach(model.packSnapshot.themes) { theme in
                                Text(theme.source == .builtin ? theme.spec.name : "\(theme.spec.name)（扩展）")
                                    .tag(theme.id)
                            }
                        }
                        if let desc = model.activeTheme.spec.description, !desc.isEmpty {
                            Text(desc).font(.caption).foregroundStyle(.secondary)
                        }
                        if model.packSnapshot.safeMode {
                            Text("安全模式已开启，已临时仅显示官方默认皮肤与布局。").font(.caption).foregroundStyle(.orange)
                        }
                        Text("启用的布局（至少保留 1 项）").font(.caption).foregroundStyle(.secondary)
                        ForEach(model.packSnapshot.layouts) { layout in
                            let isOn = model.packSnapshot.enabledLayoutIds.contains(layout.id)
                            let isLast = isOn && model.packSnapshot.enabledLayoutIds.count <= 1
                            Toggle(
                                layout.source == .builtin ? layout.spec.name : "\(layout.spec.name)（扩展）",
                                isOn: Binding(
                                    get: { isOn },
                                    set: { model.setLayoutPackEnabled(layout.id, enabled: $0) }
                                )
                            )
                            .toggleStyle(.checkbox)
                            .disabled(isLast)
                        }
                        Button("重置默认皮肤与布局") {
                            model.resetPacksToDefault()
                        }
                    }
                    Section("按键反馈") {
                        Toggle("按键音", isOn: $model.prefs.sounds)
                        Toggle("触感反馈", isOn: $model.prefs.haptics)
                    }
                    if model.prefs.split && model.previewText == nil { SplitSettings(model: model) }
                case 1:
                    Section("手势") {
                        Toggle("滑行输入", isOn: $model.prefs.glide).disabled(!model.canGlide)
                        Toggle("英文滑行选词后添加空格", isOn: $model.prefs.autoSpace).disabled(
                            model.mode != .english || !model.canGlide || !model.prefs.glide)
                        Toggle("在空格键上横滑移动光标", isOn: $model.prefs.spaceCursor)
                        Text("在中文或英文的完整、触屏布局上连续划过字母，再点选候选。按住修饰键或长按出符号后不会触发滑行。").foregroundStyle(.secondary)
                    }
                    Section("长按") {
                        Toggle("长按输入键角符号", isOn: $model.prefs.alternate)
                        Slider(value: $model.prefs.delay, in: 0.25...0.8, step: 0.05) {
                            Text("等待 \(Int((model.prefs.delay*1000).rounded())) 毫秒")
                        }.disabled(!model.prefs.alternate)
                    }
                case 2:
                    Section("内置拼音") {
                        Toggle("启用内置离线拼音（替代系统原生拼音）", isOn: Binding(
                            get: { model.prefs.usesBuiltinPinyin },
                            set: { model.prefs.builtinPinyin = $0 }
                        ))
                        Text("默认关闭：全拼与分体键盘直接走 macOS 原生拼音或第三方系统输入法（支持整句、简拼与云联想）。九宫格始终使用内置拼音词库。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Toggle("输出繁体中文", isOn: $model.prefs.traditional)
                        Toggle("使用中文标点", isOn: $model.prefs.punctuation)
                        Text("全拼用数字选词。九宫格用 2–9 输入拼音，点左侧读音筛选，回车输入数字原文。空格选当前页首词。").foregroundStyle(.secondary)
                    }
                    Section("模糊拼音") {
                        LazyVGrid(columns: [GridItem(), GridItem()], alignment: .leading, spacing: 12) {
                            ForEach(Lexicon.pairs, id: \.self) { rule in
                                Toggle(
                                    rule.replacingOccurrences(of: "/", with: "  ↔  "),
                                    isOn: Binding(
                                        get: { model.prefs.fuzzy.contains(rule) },
                                        set: {
                                            if $0 {
                                                model.prefs.fuzzy.insert(rule)
                                            } else {
                                                model.prefs.fuzzy.remove(rule)
                                            }
                                        })
                                ).toggleStyle(.checkbox)
                            }
                        }.padding(.vertical, 6)
                    }
                case 4:
                    ShortcutConfiguration(model: model)
                default:
                    Section("顶栏入口") {
                        toolbarToggle(Shortcut.voice.id, title: model.prefs.voiceButtonTitle)
                        Text("取消勾选只隐藏语音入口，保留语音快捷键。").foregroundStyle(.secondary)
                    }
                    Section {
                        Button("添加组合快捷键…", systemImage: "plus") { model.editing = Shortcut() }
                        Text("按以下顺序显示，超出宽度时可横向滚动。也可从菜单栏右键打开设置。").foregroundStyle(.secondary)
                    }
                    Section {
                        ForEach(model.prefs.order, id: \.self) { id in
                            let custom = model.prefs.shortcuts.first { $0.id == id }
                            HStack {
                                toolbarToggle(id, title: custom.map { $0.name + "   " + $0.description })
                                Spacer()
                                if let custom {
                                    Button("编辑") { model.editing = custom }
                                    Button(role: .destructive) {
                                        var p = model.prefs
                                        p.removeShortcut(id)
                                        model.prefs = p
                                    } label: {
                                        Image(systemName: "trash")
                                    }
                                }
                                ForEach([-1, 1], id: \.self) { direction in
                                    let index = model.prefs.order.firstIndex(of: id) ?? 0
                                    Button {
                                        model.prefs.order.swapAt(index, index + direction)
                                    } label: {
                                        Image(systemName: direction == -1 ? "chevron.up" : "chevron.down")
                                    }
                                    .disabled(!model.prefs.order.indices.contains(index + direction))
                                }
                            }
                        }
                    }
                }
            }.formStyle(.grouped)
        }.frame(minWidth: 480, idealWidth: 540, minHeight: 410, idealHeight: 510)
            .sheet(item: $model.editing) { shortcut in ShortcutEditor(model: model, draft: shortcut) }
    }
}

private struct ShortcutEditor: View {
    @ObservedObject var model: KeyboardState
    @State var draft: Shortcut
    @FocusState private var naming: Bool
    @Environment(\.dismiss) var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(draft.isVoice ? "豆包语音快捷键" : "组合快捷键").font(.headline)
            if draft.isVoice {
                Text("请与豆包输入法的设置保持一致。按住适用于长按说话，点按适用于单次触发的免按模式。").foregroundStyle(.secondary)
            } else {
                HStack {
                    TextField("按钮名称（留空使用组合键）", text: $draft.name).textFieldStyle(.roundedBorder).focused($naming)
                    if model.previewText == nil {
                        Button {
                            naming = true
                            model.action?("输入名称")
                        } label: { Image(systemName: "keyboard") }.help("显示或隐藏触控键盘")
                    }
                }
            }
            Picker("触发方式", selection: Binding(get: { draft.isHold }, set: { draft.hold = $0 })) {
                Text("点按一次").tag(false)
                Text("按住，松开结束").tag(true)
            }.pickerStyle(.segmented)
            HStack {
                Toggle("⌃ Ctrl", isOn: $draft.control)
                Toggle("⌥ Opt", isOn: $draft.option)
                Toggle("⇧ Shift", isOn: $draft.shift)
                Toggle("⌘ Cmd", isOn: $draft.command)
                Picker("按键", selection: $draft.key) {
                    ForEach(model.keys.keys.sorted(), id: \.self) { Text($0) }
                }.labelsHidden().frame(width: 105)
            }.toggleStyle(.button)
            HStack {
                Text(draft.description).foregroundStyle(.secondary)
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") {
                    var p = model.prefs
                    draft.name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
                    if draft.name.isEmpty { draft.name = draft.description }
                    p.saveShortcut(draft)
                    model.prefs = p
                    dismiss()
                }.keyboardShortcut(.defaultAction).disabled(
                    model.keys[draft.key] == nil)
            }
        }.padding(22).frame(width: 470).onDisappear {
            if model.previewText == nil { model.action?("结束命名") }
        }
    }
}

enum PanelSizePreset: Int, CaseIterable, Codable {
    case compact = 0
    case standard = 1
    case wide = 2

    var title: String {
        switch self {
        case .compact:  return "紧凑"
        case .standard: return "标准"
        case .wide:     return "宽屏"
        }
    }

    func size(for vf: CGSize, nine: Bool) -> CGSize {
        if nine {
            // Four rows with three letter columns and a narrower editing column.
            // Scale the keypad as a unit, before adding the optional scratchpad.
            let maxHeight: CGFloat
            switch self {
            case .compact: maxHeight = min(350, vf.height * 0.44)
            case .standard: maxHeight = min(400, vf.height * 0.50)
            case .wide: maxHeight = min(450, vf.height * 0.56)
            }
            let ratio: CGFloat = 1.12
            let height = min(maxHeight, (vf.width - 16) / ratio)
            return CGSize(width: height * ratio, height: height)
        }
        switch self {
        case .compact:
            return NSSize(width: min(vf.width - 32, 740), height: min(vf.height * 0.36, 300))
        case .standard:
            return NSSize(width: min(vf.width - 28, 920), height: min(vf.height * 0.41, 350))
        case .wide:
            return NSSize(width: min(vf.width - 20, 1140), height: min(vf.height * 0.45, 390))
        }
    }
}

struct PanelSizing: Codable {
    var preset: PanelSizePreset
    var custom: CGSize?
    var usingCustom: Bool
    var title: String { usingCustom && custom != nil ? "自定" : preset.title }

    init(nine: Bool, defaults: UserDefaults = kEldenKeyboardDefaults) {
        let prefix = nine ? "NineKey" : ""
        preset = PanelSizePreset(rawValue: defaults.object(forKey: prefix + "PanelSize") as? Int ?? 1) ?? .standard
        custom = defaults.string(forKey: prefix + "CustomPanelSize").map(NSSizeFromString)
        usingCustom = defaults.bool(forKey: prefix + "UsesCustomSize") && custom != nil
    }

    func save(nine: Bool, defaults: UserDefaults = kEldenKeyboardDefaults) {
        let prefix = nine ? "NineKey" : ""
        defaults.set(preset.rawValue, forKey: prefix + "PanelSize")
        defaults.set(usingCustom, forKey: prefix + "UsesCustomSize")
        if let custom { defaults.set(NSStringFromSize(custom), forKey: prefix + "CustomPanelSize") }
    }

    mutating func cycle() {
        if usingCustom {
            usingCustom = false
            preset = .compact
        } else if preset == .wide && custom != nil {
            usingCustom = true
        } else {
            preset = PanelSizePreset.allCases[(preset.rawValue + 1) % PanelSizePreset.allCases.count]
        }
    }
}

// Store an unclamped bottom center relative to the visible display origin.
struct PanelPlacement: Codable {
    var sizing: PanelSizing
    var anchor: CGPoint?

    static func key(layout: String, screen: CGRect) -> String {
        "Panel.v1." + (screen.height > screen.width ? "portrait." : "landscape.") + layout
    }

    static func load(_ key: String, nine: Bool, from defaults: UserDefaults) -> Self {
        if let data = defaults.data(forKey: key),
           let value = try? JSONDecoder().decode(Self.self, from: data) { return value }
        return Self(sizing: PanelSizing(nine: nine, defaults: defaults))
    }

    func save(_ key: String, to defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: key) }
    }

    mutating func record(_ frame: CGRect, in screen: CGRect, resized: Bool, previewHeight: CGFloat) {
        anchor = CGPoint(x: frame.midX - screen.minX, y: frame.minY - screen.minY)
        if resized {
            sizing.custom = CGSize(width: frame.width, height: frame.height - previewHeight)
            sizing.usingCustom = true
        }
    }

    func frame(size: CGSize, in screen: CGRect) -> CGRect {
        let offset = anchor ?? CGPoint(x: screen.width / 2, y: 14)
        let center = CGPoint(x: screen.minX + offset.x, y: screen.minY + offset.y)
        return KeyboardGeometry.frame(size: size, bottomCenter: center, in: screen.insetBy(dx: 8, dy: 8))
    }
}

enum KeyboardGeometry {
    enum Corner: CaseIterable {
        case topLeft, topRight, bottomLeft, bottomRight
        var left: Bool { self == .topLeft || self == .bottomLeft }
        var top: Bool { self == .topLeft || self == .topRight }
    }

    static func resized(_ frame: CGRect, corner: Corner, delta: CGPoint, in limit: CGRect,
                        nine: Bool = false, previewHeight: CGFloat = 0) -> CGRect {
        let requested = CGSize(width: frame.width + (corner.left ? -delta.x : delta.x),
                               height: frame.height + (corner.top ? delta.y : -delta.y))
        let fitted = fit(requested, in: limit.size, nine: nine, previewHeight: previewHeight)
        let width = min(fitted.width, corner.left ? frame.maxX - limit.minX : limit.maxX - frame.minX)
        let height = min(fitted.height, corner.top ? limit.maxY - frame.minY : frame.maxY - limit.minY)
        return CGRect(x: corner.left ? frame.maxX - width : frame.minX,
                      y: corner.top ? frame.minY : frame.maxY - height, width: width, height: height)
    }

    static let gripSize = CGSize(width: 104, height: 30)

    static func gripFrame(for keyboard: CGRect, in screen: CGRect) -> CGRect {
        let above = keyboard.midY <= screen.midY
        return CGRect(x: keyboard.midX - gripSize.width / 2,
                      y: above ? keyboard.maxY : keyboard.minY - gripSize.height,
                      width: gripSize.width, height: gripSize.height)
    }

    static func fit(_ size: CGSize, in available: CGSize, nine: Bool = false,
                    previewHeight: CGFloat = 0) -> CGSize {
        CGSize(
            width: min(available.width, max(nine ? 384 : 530, size.width.rounded())),
            height: min(max(1, available.height - 2 * gripSize.height),
                        max((nine ? 300 : 240) + previewHeight, size.height.rounded())))
    }

    static func frame(size: CGSize, bottomCenter: CGPoint, in limit: CGRect) -> CGRect {
        CGRect(x: max(limit.minX, min(bottomCenter.x - size.width / 2, limit.maxX - size.width)),
               y: max(limit.minY, min(bottomCenter.y, limit.maxY - size.height)),
               width: size.width, height: size.height)
    }
}
