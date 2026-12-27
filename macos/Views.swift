import AppKit
import QuickLook
import QuickLookThumbnailing
import SwiftUI
import UniformTypeIdentifiers

// Окно «Мостика»: те же разделы, что и в Linux. Вся логика — в Model, здесь только вид.

enum Page: String, CaseIterable, Identifiable {
    case devices, photos, shelf, history, feed, settings, diagnostics
    var id: String { rawValue }
    var title: String {
        ["devices": "Устройства", "photos": "Фото", "shelf": "Полка", "history": "История",
         "feed": "Лента", "settings": "Настройки", "diagnostics": "Диагностика"][rawValue]!
    }
    var icon: String {
        ["devices": "iphone", "photos": "photo.on.rectangle", "shelf": "tray.full", "history": "doc.on.clipboard",
         "feed": "clock.arrow.circlepath", "settings": "gearshape",
         "diagnostics": "stethoscope"][rawValue]!
    }
}

final class Navigation: ObservableObject {
    @Published var page: Page? = .devices
    @Published var settings = SettingsTab.mac
}

struct MainView: View {
    @EnvironmentObject var m: Model
    @EnvironmentObject var nav: Navigation

    var body: some View {
        NavigationView {
            List {
                ForEach(Page.allCases) { p in
                    NavigationLink(tag: p, selection: $nav.page) { page(p) } label: { Label(p.title, systemImage: p.icon) }
                }
            }
            .listStyle(.sidebar)
            .frame(minWidth: 170)
            page(.devices)
        }
        .frame(minWidth: 760, minHeight: 520)
        // install.sh заменил программу и открыл её: работает ещё прежняя — предложим перезапуск.
        .onAppear { m.refreshBuild() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in m.refreshBuild() }
        .toolbar {
            ToolbarItemGroup {
                if m.searching { ProgressView().controlSize(.small) }
                Button { m.send("refresh") } label: { Label("Найти устройства", systemImage: "arrow.clockwise") }
                    .help("Найти устройства в сети")
            }
        }
    }
    @ViewBuilder func page(_ p: Page) -> some View {
        switch p {
        case .devices: DevicesPage()
        case .photos: PhotosPage()
        case .shelf: ShelfPage(mode: .shelf)
        case .history: ShelfPage(mode: .history)
        case .feed: ShelfPage(mode: .feed)
        case .settings: SettingsPage()
        case .diagnostics: DiagnosticsPage()
        }
    }
}

// MARK: Общие элементы

struct Card<Content: View, Header: View>: View {
    let title: String
    var subtitle = ""
    @ViewBuilder var header: () -> Header
    @ViewBuilder var content: () -> Content
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !title.isEmpty { HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.title3.weight(.semibold))
                    if !subtitle.isEmpty { Text(subtitle).font(.callout).foregroundColor(.secondary) }
                }
                Spacer()
                header()
            } }
            VStack(spacing: 0) { content() }.cardBox()
        }
    }
}
extension Card where Header == EmptyView {
    init(title: String, subtitle: String = "", @ViewBuilder content: @escaping () -> Content) {
        self.init(title: title, subtitle: subtitle, header: { EmptyView() }, content: content)
    }
}

struct Row<Trailing: View>: View {
    var icon = ""
    let title: String
    var subtitle = ""
    /// Подробности — по нажатию на «i».
    var info = ""
    var last = false
    @ViewBuilder var trailing: () -> Trailing
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                if !icon.isEmpty {
                    Image(systemName: icon).frame(width: 22).foregroundColor(.accentColor)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    if !subtitle.isEmpty {
                        Text(subtitle).font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 12)
                if !info.isEmpty { Info(text: info) }
                trailing()
            }
            .padding(.horizontal, UI.pad).padding(.vertical, 9)
            if !last { Divider().padding(.leading, icon.isEmpty ? UI.pad : 48) }
        }
    }
}
extension Row where Trailing == EmptyView {
    init(icon: String = "", title: String, subtitle: String = "", info: String = "", last: Bool = false) {
        self.init(icon: icon, title: title, subtitle: subtitle, info: info, last: last, trailing: { EmptyView() })
    }
}

struct SwitchRow: View {
    var icon = ""
    let title: String
    var subtitle = ""
    var info = ""
    var last = false
    let isOn: Bool
    let set: (Bool) -> Void
    var body: some View {
        Row(icon: icon, title: title, subtitle: subtitle, info: info, last: last) {
            Toggle(title, isOn: Binding(get: { isOn }, set: set)).toggleStyle(.switch).labelsHidden()
        }
    }
}

struct PageScroll<Content: View>: View {
    @ViewBuilder var content: () -> Content
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) { content() }
                .padding(24)
                .frame(maxWidth: 820, alignment: .leading)
                .frame(maxWidth: .infinity)
        }
    }
}

/// Файлы, брошенные на карточку из Finder: пути.
func dropped(_ providers: [NSItemProvider], _ done: @escaping ([String]) -> Void) -> Bool {
    var paths: [String] = []
    let group = DispatchGroup()
    for p in providers where p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
        group.enter()
        p.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
            if let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) { paths.append(url.path) }
            group.leave()
        }
    }
    group.notify(queue: .main) { if !paths.isEmpty { done(paths) } }
    return true
}

// MARK: Устройства

struct DevicesPage: View {
    @EnvironmentObject var m: Model
    @EnvironmentObject var nav: Navigation
    /// Задержку служба присылает только с событиями: пока страница перед глазами, просим свежую.
    @State private var timer = Timer.publish(every: 5, tolerance: 1, on: .main, in: .common).autoconnect()
    var body: some View {
        PageScroll {
            if m.diag.newBuild { NewBuildBanner() }
            if let o = m.offer {
                HStack {
                    Image(systemName: "safari").foregroundColor(.accentColor)
                    Text("Продолжить с «\(m.device(o.source)?.name ?? "")»: \(o.title)").lineLimit(1)
                    Spacer()
                    Button("Открыть") { m.takeOffer() }.keyboardShortcut(.defaultAction)
                    Button { m.offer = nil } label: { Image(systemName: "xmark") }.buttonStyle(.borderless)
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.accentColor.opacity(0.12)))
            }
            if m.paired.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Нет подключённых устройств").font(.title2.weight(.semibold))
                    Text("Откройте «Мостик» на телефоне или компьютере в этой же сети, нажмите «Обновить» и выберите устройство ниже. Сравните шестизначный код на обоих экранах.")
                        .foregroundColor(.secondary)
                }
            }
            TransfersCard(flow: m.flow)
            // Кто на связи — выше: с ними и работают.
            ForEach(m.paired.filter(\.connected) + m.paired.filter { !$0.connected }) { DeviceCard(d: $0) }
            // Часы идут и без новых записей: столбцы сдвигаются вместе с ними.
            TimelineView(.everyMinute) { t in DayCard(stats: DayStats(m.items, now: t.date)) { nav.page = .feed } }
            Card(title: "Рядом", subtitle: "Устройства с «Мостиком» в этой сети", header: {
                Button(m.searching ? "Поиск…" : "Обновить") { m.send("refresh") }.disabled(m.searching)
            }) {
                if m.nearby.isEmpty {
                    Row(icon: "antenna.radiowaves.left.and.right", title: "Никого не нашли",
                        subtitle: "Проверьте, что устройство в той же Wi‑Fi и «Мостик» на нём открыт", last: true)
                }
                ForEach(Array(m.nearby.enumerated()), id: \.element.id) { i, d in
                    Row(icon: d.model.lowercased().contains("android") ? "iphone" : "desktopcomputer",
                        title: d.name, subtitle: "\(d.model) · \(d.short)", last: i == m.nearby.count - 1) {
                        Button("Подключить") { m.send("pair", d.id) }
                    }
                }
            }
        }
        .navigationTitle("Устройства")
        .onReceive(timer) { _ in if NSApp.isActive && m.hostReady { m.send("state") } }
    }
}

struct DeviceCard: View {
    @EnvironmentObject var m: Model
    @EnvironmentObject var nav: Navigation
    let d: Device
    @State private var target = false
    @State var more = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header.padding(UI.pad)
            if d.connected {
                tiles.padding(.horizontal, UI.pad).padding(.bottom, UI.pad)
                Divider()
                live
            } else { Divider() }
            settingsToggle
            if more { settings }
        }
        .cardBox()
        .overlay(RoundedRectangle(cornerRadius: UI.radius).stroke(Color.accentColor, lineWidth: 2).opacity(target ? 1 : 0))
        .onDrop(of: [UTType.fileURL], isTargeted: $target) { providers in
            dropped(providers) { m.sendFiles(d.id, $0) }
        }
    }

    // Кто это, что с ним и главное действие.
    var header: some View {
        HStack(spacing: 12) {
            DeviceBadge(d: d)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(d.name).font(.title3.weight(.semibold)).lineLimit(1)
                    Button { m.send("favorite", d.id, d.favorite ? "no" : "yes") } label: {
                        Image(systemName: d.favorite ? "star.fill" : "star").foregroundColor(d.favorite ? UI.warning : .secondary)
                    }
                    .buttonStyle(.borderless)
                    .help(d.favorite ? "Избранное: первым в списках, ему уходят файлы со значка и ⌃⌥S" : "Сделать избранным: первым в списках, ему уходят файлы со значка и ⌃⌥S")
                    .accessibilityLabel(d.favorite ? "Убрать из избранного" : "В избранное")
                }
                if d.connected {
                    HStack(spacing: 12) {
                        Fact(icon: "circle.fill", text: d.active ? "Вы за ним" : "На связи", color: UI.good).help(d.addr)
                        if d.battery >= 0 {
                            Fact(icon: d.charging ? "bolt.fill" : "battery.100", text: "\(d.battery) %",
                                 color: d.charging || d.battery > 25 ? .secondary : d.battery > 10 ? UI.warning : UI.critical)
                        }
                        Latency(now: d.rtt, history: m.latency[d.id] ?? [])
                    }
                } else {
                    Fact(icon: "circle", text: "Не в сети · подключится само")
                }
            }
            Spacer(minLength: 8)
            Button { m.pickFiles(d.id) } label: { Label(d.connected ? "Отправить файлы" : "В очередь", systemImage: "arrow.up.doc") }
                .controlSize(.large)
                .help(d.connected ? "Или перетащите файлы на карточку" : "Файлы уйдут, когда устройство подключится")
        }
    }

    var tiles: some View {
        let state = m.screens[d.id]
        let sound = m.soundTarget == d.id
        return LazyVGrid(columns: [GridItem(.adaptive(minimum: 96, maximum: 200), spacing: UI.gap)], spacing: UI.gap) {
            Tile(icon: "doc.on.clipboard", title: "Дать буфер", hint: "Отправить буфер обмена Mac на устройство") { m.clipboard(d.id) }
            Tile(icon: "arrow.down.doc", title: "Взять буфер", hint: "Забрать буфер устройства. Подтвердите на нём") { m.send("request", d.id) }
            if isAndroid(d) {
                Tile(icon: "rectangle.on.rectangle", title: state == .open ? "Экран открыт" : state == .connecting ? "Отменить" : "Экран",
                     hint: state == .open ? "Показать окно с экраном устройства"
                         : state == .connecting ? (d.screen ? "Подтвердите показ на устройстве. Нажмите, чтобы отменить" : "Подключение по отладке Android. Нажмите, чтобы отменить")
                         : d.screen ? "Экран устройства в окне. Показ подтверждается на устройстве"
                         : "Окно scrcpy: нужна «Отладка по USB», в первый раз — кабель",
                     on: state == .open, busy: state == .connecting) {
                    if state == .connecting { m.closeScreen(d.id) } else { m.openScreen(d) }
                }
                .contextMenu {
                    if state == .open { Button("Закрыть экран") { m.closeScreen(d.id) } }
                    if d.screen && state == nil { Button("Открыть через scrcpy (отладка Android)") { m.screen.open(d) } }
                }
            }
            if d.audio {
                Tile(icon: sound ? "speaker.wave.2.fill" : "speaker.wave.2", title: sound ? "Вернуть звук" : "Звук Mac",
                     hint: !MacSound.supported ? "Нужна macOS 14.2 или новее"
                         : sound ? "Звук Mac играет на устройстве, колонки Mac молчат. Нажмите, чтобы вернуть" : "Всё, что играет на Mac, — из динамика или наушников устройства",
                     on: sound, enabled: MacSound.supported) { m.toggleSound(d.id) }
            }
            Tile(icon: "folder", title: "Файлы",
                 hint: d.remoteFiles > 0 ? "Память устройства в Finder: " + (d.remoteFiles == 2 ? "просмотр и изменение" : "только просмотр")
                     : "Включите на устройстве: Мостик → Устройства → «Показывать файлы на этом ПК»",
                 enabled: d.remoteFiles > 0) { m.openFiles(d.id) }
            if d.scan { Tile(icon: "scanner", title: "Сканер", hint: "Снимите документ устройством — PDF откроется здесь") { m.scan(d.id) } }
            Tile(icon: "bell.and.waves.left.and.right", title: "Найти", hint: "Громкий звук на устройстве, даже в беззвучном режиме") { m.send("ring", d.id) }
        }
    }

    // То, что сейчас работает или требует внимания.
    @ViewBuilder var live: some View {
        if m.screens[d.id] == .open {
            Row(icon: "rectangle.on.rectangle", title: "Экран открыт в отдельном окне") { Button("Закрыть") { m.closeScreen(d.id) } }
        }
        if let mode = m.desks[d.id] {
            Row(icon: "display.2", title: mode == 0 ? "Второй экран Mac" : "Управление Mac",
                subtitle: mode == 0 ? "Монитор \((m.edgeSide(d.id) ?? .right).ofMain) · перетащите туда окна" : "Касания и клавиши устройства идут на Mac") {
                Button("Закрыть") { m.desk.close(d.id) }
            }
        }
        mouse
        if !isAndroid(d) {
            SwitchRow(icon: "cursorarrow.rays", title: "Может управлять этим Mac",
                      subtitle: m.edgeHostedBy == d.id ? "Сейчас мышь и клавиатура этого компьютера работают на Mac"
                          : m.edgeAccept.contains(d.id) && m.edgeDenied ? "Не работает: нужен «Универсальный доступ» для «Мостика»" : "",
                      info: "Мышь и клавиатура этого компьютера перейдут на Mac, если Mac стоит у края его экрана. Ctrl там — это ⌘ здесь.",
                      isOn: m.edgeAccept.contains(d.id)) { on in
                if on { m.edgeAccept.insert(d.id) } else { m.edgeAccept.remove(d.id) }
            }
        }
    }

    var mouse: some View {
        let side = m.edgeSide(d.id)
        let pc = !isAndroid(d)
        let text = side != nil && m.edgeDenied ? "Не работает: дайте «Мостику» «Универсальный доступ»"
            : side == nil ? "Выберите край экрана, у которого стоит устройство"
            : m.edgeActive == d.id ? "Сейчас \(pc ? "там" : "на устройстве") · назад — обратно за край или \(pc ? "⌃⌥Esc" : "Esc")"
            : !m.edgeOn ? "Выключено в настройках «Мостика»"
            : m.desks[d.id] != nil ? "Ждёт: устройство показывает экран Mac"
            : m.edgeReady.contains(d.id) ? "Готово · проведите мышью за край, файлы бросьте на полосу у края"
            : m.edgeIssues[d.id] != nil ? { $0.prefix(1).uppercased() + $0.dropFirst() }(EdgeIssue.text(m.edgeIssues[d.id]!, pc: pc))
            : pc ? "Ждём компьютер: разрешите на нём управление с этого Mac"
            : "Ждём устройство: включите на нём «Мостик · управление» и «Общая мышь и клавиатура»"
        return Row(icon: "keyboard", title: "Общая мышь и клавиатура", subtitle: text) {
            if side != nil && m.edgeDenied { Button("Открыть") { m.openPrivacy("Privacy_Accessibility") } }
            Picker("Край экрана", selection: Binding(get: { side?.rawValue ?? "" }, set: { m.placeEdge(d.id, EdgeSide(rawValue: $0)) })) {
                Text("Нет").tag("")
                ForEach(EdgeSide.allCases) { Text($0.title).tag($0.rawValue) }
            }
            .labelsHidden()
            .frame(width: 110)
        }
    }

    var settingsToggle: some View {
        Button { more.toggle() } label: {
            HStack(spacing: 12) {
                Image(systemName: "chevron.right").imageScale(.small).rotationEffect(.degrees(more ? 90 : 0)).frame(width: 22)
                Text("Настройки устройства")
                Spacer()
            }
            .foregroundColor(.secondary)
            .padding(.horizontal, UI.pad).padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Настройки устройства, " + (more ? "развёрнуты" : "свёрнуты"))
    }

    @ViewBuilder var settings: some View {
        Divider()
        SwitchRow(icon: "doc.on.clipboard", title: "Автобуфер", subtitle: "Скопированное на Mac сразу появится на устройстве, кроме паролей и кодов",
                  isOn: d.autoclip) { m.setAutoclip(d.id, $0) }
        SwitchRow(icon: "arrow.uturn.forward", title: "Продолжить с устройства", subtitle: "Ссылка, скопированная или открытая на нём, — кнопкой «Открыть»",
                  isOn: !m.handoffOff.contains(d.id)) { on in
            if on { m.handoffOff.remove(d.id) } else { m.handoffOff.insert(d.id) }
        }
        if d.presence {
            SwitchRow(icon: "bell", title: "Уведомления там, где вы работаете", subtitle: "Пока вы за устройством, на Mac они не всплывают",
                      info: "Вы за устройством, если Mac 2 минуты без ввода или заблокирован. Уведомления устройства в это время ждут на Mac в списке, без баннера и звука.",
                      isOn: !m.presenceOff.contains(d.id)) { on in
                if on { m.presenceOff.remove(d.id) } else { m.presenceOff.insert(d.id) }
            }
        }
        if isAndroid(d) {
            Row(icon: "display.2", title: "Экран Mac на устройстве", subtitle: "Включается на нём, в карточке Mac: «Второй экран» или «Управлять Mac»")
            SwitchRow(icon: "moon", title: "«Не беспокоить» вместе с Mac", subtitle: "Включили на одном — включится на другом",
                      info: "Для Mac нужны две Команды; что именно сделать — в «Настройках» «Мостика», раздел «Телефон».",
                      isOn: m.dndDevices.contains(d.id)) { m.focus.set(d.id, $0) }
        }
        let folders = m.sharedFolders.map(\.name).joined(separator: ", ")
        SwitchRow(icon: "folder.badge.person.crop", title: "Папки Mac на устройстве",
                  subtitle: "Увидит: " + (folders.isEmpty ? "ничего, добавьте папки в «Настройках» → «Файлы»" : folders),
                  isOn: d.files > 0) { m.send("file-share", d.id, $0 ? "1" : "0") }
        if d.files > 0 {
            SwitchRow(icon: "pencil", title: "Разрешить изменения", subtitle: "Сохранять, переименовывать и удалять файлы в этих папках",
                      isOn: d.files == 2) { m.send("file-share", d.id, $0 ? "2" : "1") }
        }
        Row(icon: "tray.and.arrow.down", title: "Папка приёма", subtitle: d.folder) {
            Button { m.openFolder(d.folder) } label: { Image(systemName: "folder") }.help("Открыть папку")
            Button("Изменить") { m.pickFolder(d.id) }
        }
        Row(icon: "info.circle", title: d.model, subtitle: [d.short, d.addr].filter { !$0.isEmpty }.joined(separator: " · "), last: true) {
            Button("Диагностика") { nav.page = .diagnostics }
            Button("Забыть…", role: .destructive) {
                if confirm("Забыть «\(d.name)»?", "Забыть", info: "Очередь отправки на это устройство будет отменена. Для новой связи понадобится сопряжение.") {
                    m.send("forget", d.id)
                }
            }
        }
    }
}

// MARK: Фото

struct Photo: Identifiable, Hashable {
    let path: String, device: String, album: String, time: Date
    var id: String { path }
    var video: Bool { isVideoFile(path) }
}

/// Снимки умных папок: <альбомы>/<устройство>/<альбом>/<файл>, новые первыми.
func photoFiles(limit: Int = 120) -> [Photo] {
    let fm = FileManager.default
    var found: [Photo] = []
    for device in (try? fm.contentsOfDirectory(atPath: albumsDir.path)) ?? [] {
        let dir = albumsDir.appendingPathComponent(device)
        for album in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] {
            let folder = dir.appendingPathComponent(album)
            for name in (try? fm.contentsOfDirectory(atPath: folder.path)) ?? [] where !name.hasPrefix(".") && (isImageFile(name) || isVideoFile(name)) {
                let path = folder.appendingPathComponent(name).path
                let time = (try? fm.attributesOfItem(atPath: path)[.modificationDate] as? Date) ?? .distantPast
                found.append(Photo(path: path, device: device, album: album, time: time))
            }
        }
    }
    return Array(found.sorted { $0.time > $1.time }.prefix(limit))
}

struct PhotosPage: View {
    @EnvironmentObject var m: Model
    @State private var photos: [Photo] = []
    var body: some View {
        Group {
            if photos.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "photo.on.rectangle").font(.system(size: 42)).foregroundColor(.secondary)
                    Text("Снимков пока нет").font(.title3.weight(.semibold))
                    Text("Включите на телефоне «Устройства → Папка и доступ → Умные папки»:\nновые фото и скриншоты сами придут на этот Mac.")
                        .multilineTextAlignment(.center).foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 12)], spacing: 12) {
                        ForEach(photos) { PhotoTile(p: $0) }
                    }
                    .padding(20)
                }
            }
        }
        .navigationTitle("Фото")
        // Пробел — Quick Look выделенного снимка, стрелки внутри листают остальные.
        .quickLookPreview($m.previewURL, in: photos.map { URL(fileURLWithPath: $0.path) })
        .onAppear { m.previewList = photos.map { URL(fileURLWithPath: $0.path) } }
        .onChange(of: photos) { m.previewList = $0.map { URL(fileURLWithPath: $0.path) } }
        .onDisappear { m.selectedFile = nil; m.previewURL = nil; m.previewList = [] }
        .toolbar {
            ToolbarItem {
                Button { NSWorkspace.shared.open(albumsDir) } label: { Label("Открыть папку", systemImage: "folder") }
            }
        }
        .onAppear(perform: reload)
        .onChange(of: m.photosVersion) { _ in reload() }
    }
    func reload() {
        DispatchQueue.global(qos: .userInitiated).async {
            let list = photoFiles()
            DispatchQueue.main.async { photos = list }
        }
    }
}

struct Thumbnail: View {
    let path: String
    var size: CGFloat = 150
    @State private var image: NSImage?
    var body: some View {
        ZStack {
            Rectangle().fill(Color(nsColor: .quaternaryLabelColor))
            if let image = image { Image(nsImage: image).resizable().scaledToFill() }
        }
        .onAppear {
            let request = QLThumbnailGenerator.Request(fileAt: URL(fileURLWithPath: path), size: CGSize(width: size, height: size),
                                                       scale: NSScreen.main?.backingScaleFactor ?? 2, representationTypes: .thumbnail)
            QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { rep, _ in
                if let rep = rep { DispatchQueue.main.async { image = rep.nsImage } }
            }
        }
    }
}

struct PhotoTile: View {
    @EnvironmentObject var m: Model
    let p: Photo
    var url: URL { URL(fileURLWithPath: p.path) }
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Thumbnail(path: p.path)
                .frame(height: 150)
                .frame(maxWidth: .infinity)
                .clipped()
                .cornerRadius(8)
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.accentColor, lineWidth: m.selectedFile == url ? 3 : 0))
                .overlay(alignment: .bottomTrailing) {
                    if p.video { Image(systemName: "play.circle.fill").font(.title2).foregroundColor(.white).shadow(radius: 3).padding(6) }
                }
            Text(p.time, style: .relative).font(.caption).foregroundColor(.secondary)
            Text("\(p.device) · \(p.album)").font(.caption2).foregroundColor(.secondary).lineLimit(1)
        }
        .contentShape(Rectangle())
        // Как в Finder: клик — выделить сразу, двойной — открыть, пробел — просмотр.
        .onTapGesture {
            m.select(url)
            if NSApp.currentEvent?.clickCount == 2 { NSWorkspace.shared.open(url) }
        }
        .onDrag { NSItemProvider(contentsOf: URL(fileURLWithPath: p.path)) ?? NSItemProvider() }
        .contextMenu {
            Button("Просмотр") { m.preview(url) }
            Button("Открыть") { NSWorkspace.shared.open(url) }
            if !p.video { Button("Копировать") { m.copyImage(p.path) } }
            Button("Показать в Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: p.path)]) }
        }
        .help("Двойной клик — открыть, пробел — просмотр, перетащите в любую программу или папку")
    }
}

// MARK: Полка, история, лента

enum ShelfMode { case shelf, history, feed }

let feeds: [(String, (ShelfItem) -> Bool)] = [
    ("Все", { _ in true }),
    ("Файлы", { $0.kind == "file" && !$0.isPhoto }),
    ("Фото", { $0.isPhoto }),
    ("Ссылки", { ["link", "page"].contains($0.kind) }),
    ("Заметки и буфер", { ["clip", "text"].contains($0.kind) }),
    ("Открытое", { ["open", "page"].contains($0.kind) }),
]

struct ShelfPage: View {
    @EnvironmentObject var m: Model
    let mode: ShelfMode
    @State private var filter = 0
    @State private var query = ""
    @State private var note = ""
    @State private var noteTarget = ""

    var shown: [ShelfItem] {
        m.items.filter { i in
            switch mode {
            case .shelf: return !i.isClip
            case .history: return i.isClip
            case .feed: return feeds[filter].1(i)
            }
        }.filter { i in
            query.isEmpty || [i.text, i.path, m.name(i.peer)].contains { $0.localizedCaseInsensitiveContains(query) }
        }
    }
    var title: String { mode == .shelf ? "Полка" : mode == .history ? "История буфера" : "Лента" }

    var body: some View {
        // Один раз за отрисовку: отбор и поиск идут по всем записям.
        let shown = self.shown
        PageScroll {
            if mode == .feed {
                Picker("", selection: $filter) {
                    ForEach(feeds.indices, id: \.self) { Text(feeds[$0].0).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden()
                Text("Файлы, фото, ссылки, заметки и открытое на других устройствах за сутки. Хранится только на этом Mac.")
                    .font(.callout).foregroundColor(.secondary)
            }
            if mode == .history {
                Card(title: "") {
                    SwitchRow(title: "Вести историю буфера",
                              subtitle: "Текст и картинки, полученные и отправленные. До 40 записей за сутки, закреплённые дольше.",
                              last: true, isOn: m.history) { on in
                        if on { m.send("edit", "", "history-on") }
                        else if confirm("Отключить и очистить историю буфера на этом Mac?", "Отключить", info: "Будут удалены и закреплённые записи.") {
                            m.send("edit", "", "history-off")
                        }
                    }
                }
            }
            if mode == .shelf { composer }
            TextField("Поиск по тексту, файлу или устройству", text: $query).textFieldStyle(.roundedBorder)
            if shown.isEmpty {
                Text(mode == .history && !m.history ? "История выключена" : "Здесь пока пусто")
                    .foregroundColor(.secondary).frame(maxWidth: .infinity).padding(30)
            } else {
                // Строятся только видимые строки.
                LazyVStack(spacing: 0) {
                    ForEach(shown) { i in
                        ItemRow(m: m, i: i, peer: m.device(i.peer)?.name ?? m.name(i.peer),
                                selected: i.localFile != nil && m.selectedFile == i.localFile, last: i.id == shown.last?.id).equatable()
                    }
                }
                .cardBox()
            }
        }
        .navigationTitle(title)
        .quickLookPreview($m.previewURL, in: shown.compactMap { $0.localFile })
        .onAppear { m.refreshLocalFiles(); m.previewList = self.shown.compactMap { $0.localFile } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in m.refreshLocalFiles() }
        .onChange(of: shown.map(\.id)) { _ in
            // Поиск или удаление убрали выделенное из списка — снимаем выделение.
            let list = shown.compactMap { $0.localFile }
            m.previewList = list
            if let s = m.selectedFile, !list.contains(s) { m.selectedFile = nil }
        }
        .onDisappear { m.selectedFile = nil; m.previewURL = nil; m.previewList = [] }
    }

    var composer: some View {
        let targets = m.paired.filter(\.shelf)
        return Card(title: "Новая заметка", subtitle: "Только выбранному устройству, буфер не меняется. Не на связи — доставим при подключении (сутки).") {
            VStack(alignment: .leading, spacing: 8) {
                TextEditor(text: $note).font(.body).frame(height: 70)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(nsColor: .separatorColor)))
                HStack {
                    Picker("Кому", selection: $noteTarget) {
                        ForEach(targets) { Text($0.label).tag($0.id) }
                    }
                    .frame(maxWidth: 320)
                    Spacer()
                    Button("Вставить из буфера") { note = NSPasteboard.general.string(forType: .string) ?? note }
                    Button("Отправить") {
                        m.send("note", noteTarget, note)
                        note = ""
                    }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || noteTarget.isEmpty)
                }
            }
            .padding(12)
            .onAppear { if noteTarget.isEmpty { noteTarget = targets.first?.id ?? "" } }
        }
    }
}

/// Не следит за Model: строку перерисовывает только перемена в ней самой.
struct ItemRow: View, Equatable {
    let m: Model
    let i: ShelfItem
    let peer: String
    let selected: Bool
    let last: Bool
    @State private var over = false
    static func == (a: ItemRow, b: ItemRow) -> Bool { a.i == b.i && a.peer == b.peer && a.selected == b.selected && a.last == b.last }
    static let when: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "dd.MM HH:mm"
        return f
    }()

    var kind: String {
        ["link": "Ссылка", "text": "Заметка", "file": "Файл", "clip": "Буфер", "image": "Картинка",
         "page": "Страница", "open": "Открыто"][i.kind] ?? "Запись"
    }
    var who: String {
        let elsewhere = ["page", "open"].contains(i.kind)
        var s = (elsewhere ? "на «" : i.incoming ? "от «" : "для «") + peer + "»"
        if i.kind == "page", let host = URL(string: i.path)?.host { s += " · " + host.replacingOccurrences(of: "www.", with: "") }
        return s
    }
    var fileURL: URL? { i.localFile }
    var openURL: URL? {
        switch i.kind {
        case "link": return URL(string: i.text)
        case "page": return URL(string: i.path)
        default: return fileURL
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                if i.isPhoto, fileURL != nil {
                    Thumbnail(path: i.path, size: 64).frame(width: 64, height: 44).clipped().cornerRadius(5)
                } else {
                    Image(systemName: ["link": "link", "page": "safari", "file": "doc", "open": "clock.arrow.circlepath",
                                       "text": "note.text"][i.kind] ?? "doc.on.clipboard")
                        .frame(width: 22).foregroundColor(.accentColor)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(i.text.split(separator: "\n").first.map(String.init) ?? "").lineLimit(2)
                    Text((i.pinned ? "★ " : "") + "\(kind) · \(Self.when.string(from: i.time)) · \(who)" + (i.pending ? " · ждёт доставки" : ""))
                        .font(.caption).foregroundColor(.secondary)
                }
                Spacer(minLength: 8)
                Group {
                    // Редкие кнопки — слева и при наведении: главные не сдвигаются из-под курсора.
                    if over || selected {
                        Button { m.send("edit", i.id, "remove") } label: { Image(systemName: "trash") }.help("Убрать запись")
                    }
                    if !i.pending && (over || selected || i.pinned) {
                        Button { m.send("edit", i.id, "pin") } label: { Image(systemName: i.pinned ? "pin.slash" : "pin") }
                            .help(i.pinned ? "Открепить" : "Закрепить")
                    }
                    if i.kind == "image" {
                        Button { m.copyImage(i.path) } label: { Image(systemName: "doc.on.doc") }.help("Копировать картинку")
                    } else if !["file", "open"].contains(i.kind) {
                        Button { m.copyText(i.kind == "page" ? i.path : i.text) } label: { Image(systemName: "doc.on.doc") }.help("Копировать")
                    }
                    if let f = fileURL {
                        Button { m.preview(f) } label: { Image(systemName: "eye") }.help("Просмотр (пробел)")
                        Button { NSWorkspace.shared.activateFileViewerSelecting([f]) } label: { Image(systemName: "folder") }.help("Показать в Finder")
                    }
                    if let u = openURL {
                        Button { NSWorkspace.shared.open(u) } label: {
                            Image(systemName: ["link", "page"].contains(i.kind) ? "arrow.up.forward.square" : "arrow.up.doc")
                        }.help("Открыть")
                    }
                }
                .buttonStyle(.borderless)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(selected ? Color.accentColor.opacity(0.15) : over ? Color.primary.opacity(0.04) : Color.clear)
            .contentShape(Rectangle())
            .onHover { over = $0 }
            .contextMenu {
                if let u = openURL { Button("Открыть") { NSWorkspace.shared.open(u) } }
                if let f = fileURL { Button("Показать в Finder") { NSWorkspace.shared.activateFileViewerSelecting([f]) } }
                if !i.pending { Button(i.pinned ? "Открепить" : "Закрепить") { m.send("edit", i.id, "pin") } }
                Button("Убрать запись") { m.send("edit", i.id, "remove") }
            }
            // Файл: клик — выделить сразу (пробел — просмотр), двойной клик — открыть.
            .onTapGesture {
                if let f = fileURL { m.select(f) }
                if NSApp.currentEvent?.clickCount == 2, let u = openURL { NSWorkspace.shared.open(u) }
            }
            .onDrag { fileURL.flatMap { NSItemProvider(contentsOf: $0) } ?? NSItemProvider(object: i.text as NSString) }
            if !last { Divider().padding(.leading, 46) }
        }
    }
}

// MARK: Настройки

enum SettingsTab: String, CaseIterable, Identifiable {
    case mac = "Основные", mouse = "Мышь и клавиатура", phone = "Телефон", files = "Файлы"
    var id: String { rawValue }
}

struct SettingsPage: View {
    @EnvironmentObject var m: Model
    @EnvironmentObject var nav: Navigation
    var body: some View {
        // Автозапуск могли поменять в Системных настройках: сверяемся при показе и возвращении в «Мостик».
        content
            .onAppear { m.loginItem = LoginItem.enabled; m.refreshPermissions() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                m.loginItem = LoginItem.enabled
                m.refreshPermissions()
            }
    }
    var content: some View {
        PageScroll {
            PermissionsCard()
            Picker("Раздел настроек", selection: $nav.settings) {
                ForEach(SettingsTab.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden()
            switch nav.settings {
            case .mac: macTab
            case .mouse: mouseTab
            case .phone: phoneTab
            case .files: filesTab
            }
        }
        .navigationTitle("Настройки")
    }

    @ViewBuilder var macTab: some View {
        Card(title: "Запуск и защита") {
            SwitchRow(icon: "power", title: "Открывать при входе в систему",
                      subtitle: !LoginItem.supported ? "Нужна macOS 13 или новее"
                        : LoginItem.pending ? "Ждёт разрешения: Системные настройки → Основные → Объекты входа" : "",
                      isOn: m.loginItem) { on in
                if let error = LoginItem.set(on) { m.notify("Автозапуск", error) }
                m.loginItem = LoginItem.enabled
            }
            Row(icon: "lock", title: "Блокировать Mac, когда вы уходите", subtitle: "Если это устройство пропало со связи",
                info: "Устройство пропало со связи и не вернулось — Mac блокируется. Заметить уход сеть может до 2 минут, плюс задержка. Не блокирует, если за Mac работают или смотрят видео.", last: true) {
                Picker("Устройство", selection: $m.awayDevice) {
                    Text("Выключено").tag("")
                    ForEach(m.paired) { Text($0.name).tag($0.id) }
                }
                .labelsHidden()
                .frame(width: 150)
                if !m.awayDevice.isEmpty {
                    Picker("Задержка", selection: $m.awayDelay) {
                        Text("через 30 с").tag(30)
                        Text("через 1 мин").tag(60)
                        Text("через 3 мин").tag(180)
                        Text("через 5 мин").tag(300)
                    }
                    .labelsHidden()
                    .frame(width: 120)
                }
            }
        }
        Card(title: "Строка меню и клавиши") {
            SwitchRow(icon: "keyboard", title: "Горячие клавиши",
                      subtitle: Hotkeys.keys.map(\.title).joined(separator: "\n")
                        + (m.hotkeysBusy.isEmpty ? "" : "\nЗаняты другой программой: " + m.hotkeysBusy.map { String($0.prefix(3)) }.joined(separator: ", ")),
                      info: "Быстрый получатель — единственное избранное устройство на связи (★), иначе единственное на связи. Без него появится выбор.",
                      isOn: m.hotkeysOn) { m.hotkeysOn = $0 }
            SwitchRow(icon: "battery.75", title: "Заряд устройства в строке меню", subtitle: "Файлы, брошенные на значок, уходят этому же устройству",
                      isOn: m.batteryInBar) { m.batteryInBar = $0 }
            SwitchRow(icon: "battery.25", title: "Предупреждать о низком заряде", subtitle: "На 15 % и 5 %, если устройство не заряжается", last: true,
                      isOn: m.batteryWarn) { m.batteryWarn = $0 }
        }
        Card(title: "О программе") {
            Row(icon: "bell", title: "Уведомления", subtitle: "Баннеры, звук и кнопки ответа — в системных настройках") {
                Button("Открыть") { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.notifications")!) }
            }
            Row(icon: "info.circle", title: "Мостик \(Build.version)", subtitle: "Прямой обмен в локальной сети, без облака", last: true) {
                Link("Исходный код", destination: repoURL)
            }
        }
    }

    @ViewBuilder var mouseTab: some View {
        Card(title: "") {
            SwitchRow(icon: "cursorarrow.rays", title: "Общая мышь и клавиатура", subtitle: "Курсор уходит за край экрана на устройство. Назад — обратно за край или Esc",
                      info: "На устройстве нужна служба «Мостик · управление» (специальные возможности Android), на Mac — «Универсальный доступ» для «Мостика». С соседнего компьютера вместо Esc — ⌃⌥Esc.",
                      last: true, isOn: m.edgeOn) { m.edgeOn = $0 }
        }
        PlacementCard()
    }

    @ViewBuilder var phoneTab: some View {
        Card(title: "На Mac с телефона") {
            Row(icon: "phone", title: "Звонки и сообщения", subtitle: "Включаются на телефоне: «Мостик» → карточка Mac → «Включить»",
                info: "Входящий звонок — уведомление с «Отклонить» и «Ответить на телефоне», пропущенные и сообщения — обычные уведомления. На телефоне нужен доступ к уведомлениям для «Мостика».")
            SwitchRow(icon: "music.note", title: "Музыка телефона в «Сейчас играет»", subtitle: "Кнопки Пункта управления и медиаклавиши управляют плеером телефона",
                      info: "На телефоне нужен доступ к уведомлениям для «Мостика».", isOn: m.phoneMediaOn) { m.phoneMediaOn = $0 }
            Row(icon: "moon", title: "«Не беспокоить» вместе с телефоном",
                subtitle: m.dndDenied ? "Чтобы видеть «Фокус» Mac, нужен «Полный доступ к диску»" : "Включается в настройках устройства",
                info: "На Mac «Фокус» от телефона включают Команды «\(FocusSync.onShortcut)» и «\(FocusSync.offShortcut)» (действие «Включить/выключить фокус»); на телефоне нужен «Доступ к режиму „Не беспокоить“».", last: true) {
                if m.dndDenied { Button("Открыть") { m.openPrivacy("Privacy_AllFiles") } }
            }
        }
        Card(title: "С Mac на телефон") {
            SwitchRow(icon: "play.rectangle", title: "Предлагать открытые PDF, видео и музыку", subtitle: "Устройство откроет файл с той же страницы или секунды",
                      info: "Просмотр, Skim, QuickTime и VLC. С устройства файл можно вернуть сюда. macOS один раз спросит разрешение управлять этими программами.",
                      last: true, isOn: m.continueOn) { m.continueOn = $0 }
        }
    }

    @ViewBuilder var filesTab: some View {
        Card(title: "Куда приходит") {
            Row(icon: "tray.and.arrow.down", title: "Принятые файлы", subtitle: m.downloadDir + " / имя устройства · ID") {
                Button { m.openFolder(m.downloadDir) } label: { Image(systemName: "folder") }.help("Открыть папку")
                Button("Изменить") { m.pickFolder("") }
            }
            Row(icon: "photo.on.rectangle", title: "Фото и скриншоты", subtitle: "«Изображения/Мостик» · включается на телефоне в «Умных папках»", last: true) {
                Button { NSWorkspace.shared.open(albumsDir) } label: { Image(systemName: "folder") }.help("Открыть папку")
            }
        }
        Card(title: "Папки Mac для устройств", subtitle: "Их увидят устройства, которым вы это разрешили в карточке", header: {
            Button("Добавить папку…") { addFolder() }
        }) {
            if m.sharedFolders.isEmpty { Row(icon: "folder.badge.minus", title: "Ничего не открыто", last: true) }
            ForEach(Array(m.sharedFolders.enumerated()), id: \.element) { n, f in
                Row(icon: "folder", title: f.name, subtitle: f.path, last: n == m.sharedFolders.count - 1) {
                    Button { m.sharedFolders.removeAll { $0 == f } } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless).help("Больше не показывать устройствам")
                }
            }
        }
    }
    func addFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK else { return }
        for url in panel.urls where !m.sharedFolders.contains(where: { $0.path == url.path }) {
            m.sharedFolders.append(SharedFolder(name: FileManager.default.displayName(atPath: url.path), path: url.path))
        }
    }
}

extension ShelfItem {
    /// Файл или картинка записи, если он есть на этом Mac.
    var localFile: URL? {
        onDisk ? URL(fileURLWithPath: path) : nil
    }
}

// MARK: - Разрешения и расположение

/// Какие разрешения macOS есть у «Мостика» и что без них не работает.
struct PermissionsCard: View {
    @EnvironmentObject var m: Model
    var body: some View {
        let p = m.permissions
        if !(p.accessibility && p.screen && p.disk) {
            Card(title: "Разрешения macOS", subtitle: "Без них часть функций не работает. После выдачи перезапустите «Мостик». Нет «Мостика» в списке — «+» → Программы → «Мостик».") {
                if !p.accessibility {
                    Row(icon: "exclamationmark.triangle", title: "Универсальный доступ",
                        subtitle: "Клавиатура и мышь на устройстве, второй экран (касания), страница PDF в Просмотре") {
                        Button("Открыть") { m.openPrivacy("Privacy_Accessibility") }
                    }
                }
                if !p.screen {
                    Row(icon: "exclamationmark.triangle", title: "Запись экрана",
                        subtitle: "Второй экран и «Управлять Mac» с планшета") {
                        Button("Открыть") { m.openPrivacy("Privacy_ScreenCapture") }
                    }
                }
                if !p.disk {
                    Row(icon: "exclamationmark.triangle", title: "Полный доступ к диску",
                        subtitle: "«Не беспокоить» вместе с телефоном (видеть «Фокус» Mac)", last: true) {
                        Button("Открыть") { m.openPrivacy("Privacy_AllFiles") }
                    }
                }
            }
        }
    }
}

/// Расположение устройств вокруг экрана Mac (как в Linux): курсор уходит на устройство за этот край.
struct PlacementCard: View {
    @EnvironmentObject var m: Model
    var body: some View {
        Card(title: "Где стоят устройства", subtitle: "Нажмите на край и выберите устройство. Файл, перетащенный к краю, тоже уйдёт на него") {
            VStack(spacing: 6) {
                tile(.top)
                HStack(spacing: 6) {
                    tile(.left)
                    VStack(spacing: 4) {
                        Image(systemName: "laptopcomputer").font(.system(size: 34)).foregroundColor(.accentColor)
                        Text("Этот Mac").font(.callout)
                    }
                    .frame(width: 170, height: 96)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color.accentColor.opacity(0.1)))
                    tile(.right)
                }
                tile(.bottom)
                if m.edgeDenied && !m.edgeSides.isEmpty {
                    Label("Курсор не перейдёт: нужен «Универсальный доступ»", systemImage: "exclamationmark.triangle.fill").font(.callout)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(UI.pad)
        }
    }

    /// Сторона экрана: кто там стоит и готов ли он. Нажатие — выбор устройства.
    func tile(_ side: EdgeSide) -> some View {
        let fp = m.edgeSides[side.rawValue]
        let d = fp.flatMap { m.device($0) }
        let ready = d.map { $0.connected && m.edgeReady.contains($0.id) } ?? false
        let state = d == nil ? "Свободно" : !d!.connected ? "Не в сети" : ready ? "Готово" : "Ждём устройство"
        return ZStack {
            RoundedRectangle(cornerRadius: 10).fill(d == nil ? Color.clear : Color.primary.opacity(0.045))
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(ready ? UI.good : UI.line, style: StrokeStyle(lineWidth: ready ? 1.5 : 1, dash: d == nil ? [5, 4] : []))
            VStack(spacing: 3) {
                Image(systemName: d == nil ? "plus" : DeviceBadge(d: d!).icon).font(.system(size: 18)).foregroundColor(d == nil ? .secondary : .accentColor)
                Text(d?.name ?? side.title).font(.callout).lineLimit(1)
                Text(d == nil ? state : side.title + " · " + state.lowercased()).font(.caption).foregroundColor(.secondary).lineLimit(1)
            }
            .padding(.horizontal, 6)
            // Меню поверх рисунка, во всю плитку: без размера у подписи нажималась бы одна точка в середине.
            Menu {
                Button("Никого") { if let fp = fp { m.placeEdge(fp, nil) } }
                ForEach(m.paired) { dev in Button(dev.name) { m.placeEdge(dev.id, side) } }
            } label: { Color.clear.frame(width: 170, height: 78).contentShape(Rectangle()) }
                .buttonStyle(.plain).menuIndicator(.hidden)
                .accessibilityLabel("\(side.title): \(d?.name ?? "свободно"), \(state)")
        }
        .frame(width: 170, height: 78)
        .help(d == nil ? "Выберите устройство у этого края" : state)
    }
}
