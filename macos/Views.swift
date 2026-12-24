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
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.title3.weight(.semibold))
                    if !subtitle.isEmpty { Text(subtitle).font(.callout).foregroundColor(.secondary) }
                }
                Spacer()
                header()
            }
            VStack(spacing: 0) { content() }
                .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color(nsColor: .separatorColor).opacity(0.6)))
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
                trailing()
            }
            .padding(.horizontal, 12).padding(.vertical, 9)
            if !last { Divider().padding(.leading, icon.isEmpty ? 12 : 46) }
        }
    }
}
extension Row where Trailing == EmptyView {
    init(icon: String = "", title: String, subtitle: String = "", last: Bool = false) {
        self.init(icon: icon, title: title, subtitle: subtitle, last: last, trailing: { EmptyView() })
    }
}

struct SwitchRow: View {
    let title: String
    var subtitle = ""
    var last = false
    let isOn: Bool
    let set: (Bool) -> Void
    var body: some View {
        Row(title: title, subtitle: subtitle, last: last) {
            Toggle("", isOn: Binding(get: { isOn }, set: set)).toggleStyle(.switch).labelsHidden()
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
            ForEach(m.paired) { DeviceCard(d: $0) }
            if !m.transfers.isEmpty {
                Card(title: "Передачи") {
                    let list = m.transfers.values.sorted { $0.id < $1.id }
                    ForEach(Array(list.enumerated()), id: \.element.id) { i, t in
                        Row(icon: t.incoming ? "arrow.down.circle" : "arrow.up.circle", title: t.name,
                            subtitle: (t.incoming ? "от " : "для ") + m.name(t.source), last: i == list.count - 1) {
                            ProgressView(value: t.total > 0 ? t.done / t.total : 0).frame(width: 160)
                        }
                    }
                }
            }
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
    }
}

struct DeviceCard: View {
    @EnvironmentObject var m: Model
    let d: Device
    @State private var target = false

    var body: some View {
        Card(title: (d.favorite ? "★ " : "") + d.name, subtitle: d.status, header: {
            HStack {
                Button { m.pickFiles(d.id) } label: { Label(d.connected ? "Файлы" : "В очередь", systemImage: "doc.badge.arrow.up") }
                    .help("Выбрать файлы или перетащить на карточку")
                if d.connected {
                    Button { m.clipboard(d.id) } label: { Label("Буфер", systemImage: "doc.on.clipboard") }
                        .help("Отправить буфер обмена Mac")
                }
            }
        }) {
            if d.connected {
                Row(icon: "folder", title: "Файлы устройства",
                    subtitle: d.remoteFiles > 0 ? "Память устройства в Finder · " + (d.remoteFiles == 2 ? "просмотр и изменение" : "только просмотр")
                        : "Включите на устройстве: Мостик → Устройства → «Показывать файлы на этом ПК»") {
                    if d.remoteFiles > 0 { Button("Открыть") { m.openFiles(d.id) } }
                }
                if isAndroid(d) {
                    let state = m.screens[d.id]
                    Row(icon: "rectangle.on.rectangle", title: "Экран устройства",
                        subtitle: state == .open ? "Открыт в отдельном окне · мышь и клавиатура Mac управляют устройством"
                            : state == .connecting ? (d.screen ? "Подтвердите показ на устройстве…" : "Подключение по отладке Android…")
                            : d.screen ? "Без отладки и кабеля; каждый раз подтвердите показ на устройстве. Для управления включите на нём «Общая мышь и клавиатура»"
                            : "Окно scrcpy: нужна «Отладка по USB», в первый раз — кабель. Без отладки — с новой версией «Мостика» на устройстве") {
                        switch state {
                        case .open:
                            Button("Показать") { m.openScreen(d) }
                            Button("Закрыть") { m.closeScreen(d.id) }
                        case .connecting:
                            ProgressView().controlSize(.small)
                            Button("Отмена") { m.closeScreen(d.id) }
                        case nil:
                            if d.screen { Button("scrcpy") { m.screen.open(d) }.help("Запасной вариант: через отладку Android") }
                            Button("Открыть") { m.openScreen(d) }
                        }
                    }
                }
                if d.audio {
                    let on = m.soundTarget == d.id
                    Row(icon: on ? "speaker.wave.2.fill" : "speaker.wave.2", title: "Звук Mac на устройстве",
                        subtitle: !MacSound.supported ? "Нужна macOS 14.2 или новее"
                            : on ? "Звук Mac играет на устройстве · колонки Mac молчат"
                            : "Всё, что играет на Mac, — из динамика или наушников устройства") {
                        Button(on ? "Вернуть на Mac" : "Включить") { m.toggleSound(d.id) }.disabled(!MacSound.supported)
                    }
                }
                do {
                    let side = m.edgeSide(d.id)
                    let pc = !isAndroid(d)
                    Row(icon: "keyboard", title: "Клавиатура и мышь",
                        subtitle: side != nil && m.edgeDenied ? "Не работает: дайте «Мостику» «Универсальный доступ» (Настройки → Конфиденциальность и безопасность)"
                            : side == nil ? "Поставьте устройство к краю экрана: курсор Mac перейдёт на него за этот край"
                            : m.edgeActive == d.id ? "Сейчас мышь и клавиатура \(pc ? "там" : "на устройстве") · назад — обратно за край или \(pc ? "⌃⌥Esc" : "Esc")"
                            : !m.edgeOn ? "\(side!.title) от Mac · выключено в настройках «Мостика»"
                            : m.desks[d.id] != nil ? "\(side!.title) от Mac · пока устройство показывает экран Mac, общая мышь на нём выключена"
                            : m.edgeReady.contains(d.id) ? "\(side!.title) от Mac · проведите мышью за край; файлы — бросьте на полосу у края"
                            : m.edgeIssues[d.id] != nil ? "\(side!.title) от Mac · " + EdgeIssue.text(m.edgeIssues[d.id]!, pc: pc)
                            : pc ? "\(side!.title) от Mac · ждём компьютер: разрешите на нём управление с этого Mac"
                            : "\(side!.title) от Mac · ждём устройство: включите на нём «Мостик · управление» и «Общая мышь и клавиатура» для этого Mac") {
                        Picker("", selection: Binding(get: { side?.rawValue ?? "" }, set: { m.placeEdge(d.id, EdgeSide(rawValue: $0)) })) {
                            Text("Не размещено").tag("")
                            ForEach(EdgeSide.allCases) { Text($0.title).tag($0.rawValue) }
                        }
                        .labelsHidden()
                        .frame(width: 150)
                        if side != nil && m.edgeDenied {
                            Button("Открыть") { m.openPrivacy("Privacy_Accessibility") }
                        }
                    }
                }
                if !isAndroid(d) {
                    SwitchRow(title: "Разрешить управлять этим Mac",
                              subtitle: m.edgeHostedBy == d.id ? "Сейчас мышь и клавиатура этого компьютера работают на Mac"
                                  : m.edgeAccept.contains(d.id) && m.edgeDenied ? "Не работает: дайте «Мостику» «Универсальный доступ» (Настройки → Конфиденциальность и безопасность)"
                                  : "Мышь и клавиатура этого компьютера перейдут на Mac, если Mac стоит у края его экрана. Ctrl там — это ⌘ здесь",
                              isOn: m.edgeAccept.contains(d.id)) { on in
                        if on { m.edgeAccept.insert(d.id) } else { m.edgeAccept.remove(d.id) }
                    }
                }
                if isAndroid(d) {
                    SwitchRow(title: "«Не беспокоить» вместе с Mac",
                              subtitle: "Включили на Mac — включится на устройстве, и наоборот (настройка — в «Мостик» → Настройки → Телефон на Mac)",
                              isOn: m.dndDevices.contains(d.id)) { m.focus.set(d.id, $0) }
                }
                if let mode = m.desks[d.id] {
                    Row(icon: "display.2", title: mode == 0 ? "Второй экран Mac" : "Управление Mac",
                        subtitle: mode == 0 ? "Монитор \((m.edgeSide(d.id) ?? .right).ofMain) показан на устройстве · перетащите туда окна"
                            : "Экран Mac показан на устройстве · касания и клавиши идут на Mac") {
                        Button("Закрыть") { m.desk.close(d.id) }
                    }
                } else if isAndroid(d) {
                    Row(icon: "display.2", title: "Экран Mac на устройстве",
                        subtitle: "На устройстве в карточке Mac: «Второй экран» или «Управлять ПК»") { EmptyView() }
                }
                if d.scan {
                    Row(icon: "scanner", title: "Сканер", subtitle: "Снимите документ устройством — PDF откроется здесь") {
                        Button("Отсканировать") { m.scan(d.id) }
                    }
                }
                Row(icon: "doc.on.clipboard", title: "Буфер обмена", subtitle: "Отправить буфер Mac или забрать буфер устройства") {
                    Button("Запросить") { m.send("request", d.id) }.help("Подтвердите на устройстве")
                }
                Row(icon: "bell.and.waves.left.and.right", title: "Найти устройство", subtitle: "Громкий звук, даже в беззвучном режиме") {
                    Button("Позвонить") { m.send("ring", d.id) }
                }
            }
            SwitchRow(title: "Автобуфер", subtitle: "Скопированное на Mac сразу появится на устройстве. Пароли и коды не уходят.",
                      isOn: d.autoclip) { m.setAutoclip(d.id, $0) }
            SwitchRow(title: "Предлагать продолжить с устройства", subtitle: "Ссылка или страница, открытая на устройстве, — кнопкой «Открыть»",
                      isOn: !m.handoffOff.contains(d.id)) { on in
                if on { m.handoffOff.remove(d.id) } else { m.handoffOff.insert(d.id) }
            }
            if d.presence {
                SwitchRow(title: "Уведомления там, где вы работаете",
                          subtitle: "Пока вы за устройством (Mac 2 минуты без ввода или заблокирован), его уведомления на Mac не всплывают, а ждут в списке.",
                          isOn: !m.presenceOff.contains(d.id)) { on in
                    if on { m.presenceOff.remove(d.id) } else { m.presenceOff.insert(d.id) }
                }
            }
            let folders = m.sharedFolders.map(\.name).joined(separator: ", ")
            SwitchRow(title: "Папки Mac на устройстве",
                      subtitle: "Устройство увидит: \(folders.isEmpty ? "ничего (добавьте в «Настройках»)" : folders). Оно откроет их в «Файлах» Android и в окнах выбора файлов.",
                      isOn: d.files > 0) { m.send("file-share", d.id, $0 ? "1" : "0") }
            if d.files > 0 {
                SwitchRow(title: "Разрешить изменения", subtitle: "Устройство сможет сохранять, переименовывать и удалять файлы в этих папках",
                          isOn: d.files == 2) { m.send("file-share", d.id, $0 ? "2" : "1") }
            }
            SwitchRow(title: "Избранное", subtitle: "Первым в списках и в меню отправки", isOn: d.favorite) {
                m.send("favorite", d.id, $0 ? "yes" : "no")
            }
            Row(icon: "", title: "Папка приёма", subtitle: d.folder) {
                Button { m.openFolder(d.folder) } label: { Image(systemName: "folder") }.help("Открыть папку")
                Button("Изменить") { m.pickFolder(d.id) }
            }
            HStack {
                Spacer()
                Button("Забыть устройство", role: .destructive) {
                    if confirm("Забыть «\(d.name)»?", "Забыть", info: "Очередь отправки на это устройство будет отменена. Для новой связи понадобится сопряжение.") {
                        m.send("forget", d.id)
                    }
                }
                .foregroundColor(.red)
                .buttonStyle(.borderless)
                Spacer()
            }
            .padding(10)
        }
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.accentColor, lineWidth: 2).opacity(target ? 1 : 0).padding(-6))
        .onDrop(of: [UTType.fileURL], isTargeted: $target) { providers in
            dropped(providers) { m.sendFiles(d.id, $0) }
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
                Card(title: "Записи") {
                    ForEach(Array(shown.enumerated()), id: \.element.id) { n, i in
                        ItemRow(i: i, last: n == shown.count - 1)
                    }
                }
            }
        }
        .navigationTitle(title)
        .quickLookPreview($m.previewURL, in: shown.compactMap { $0.localFile })
        .onAppear { m.previewList = shown.compactMap { $0.localFile } }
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

struct ItemRow: View {
    @EnvironmentObject var m: Model
    let i: ShelfItem
    let last: Bool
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
        var s = (elsewhere ? "на " : i.incoming ? "от " : "для ") + m.name(i.peer)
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
                    if !i.pending {
                        Button { m.send("edit", i.id, "pin") } label: { Image(systemName: i.pinned ? "pin.slash" : "pin") }
                            .help(i.pinned ? "Открепить" : "Закрепить")
                    }
                    Button { m.send("edit", i.id, "remove") } label: { Image(systemName: "trash") }.help("Убрать запись")
                }
                .buttonStyle(.borderless)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(fileURL != nil && m.selectedFile == fileURL ? Color.accentColor.opacity(0.15) : Color.clear)
            .contentShape(Rectangle())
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

struct SettingsPage: View {
    @EnvironmentObject var m: Model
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
            PlacementCard()
            Card(title: "Файлы") {
                Row(icon: "tray.and.arrow.down", title: "Папка для принятых файлов", subtitle: m.downloadDir + " / имя устройства · ID") {
                    Button { m.openFolder(m.downloadDir) } label: { Image(systemName: "folder") }.help("Открыть папку")
                    Button("Изменить") { m.pickFolder("") }
                }
                Row(icon: "photo.on.rectangle", title: "Фото и скриншоты (умные папки)",
                    subtitle: "«Изображения/Мостик/устройство/альбом» — включается на телефоне", last: true) {
                    Button { NSWorkspace.shared.open(albumsDir) } label: { Image(systemName: "folder") }.help("Открыть папку")
                }
            }
            Card(title: "Папки Mac для устройств", subtitle: "Что увидят устройства, которым вы открыли папки Mac (переключатель в карточке устройства).", header: {
                Button("Добавить папку…") { addFolder() }
            }) {
                if m.sharedFolders.isEmpty {
                    Row(icon: "folder.badge.minus", title: "Ничего не открыто", last: true)
                }
                ForEach(Array(m.sharedFolders.enumerated()), id: \.element) { n, f in
                    Row(icon: "folder", title: f.name, subtitle: f.path, last: n == m.sharedFolders.count - 1) {
                        Button { m.sharedFolders.removeAll { $0 == f } } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless).help("Больше не показывать устройствам")
                    }
                }
            }
            Card(title: "Mac", subtitle: "Быстрый получатель — единственное избранное устройство на связи (★), иначе единственное на связи. Без него появится выбор.") {
                SwitchRow(title: "Открывать «Мостик» при входе в систему",
                          subtitle: !LoginItem.supported ? "Нужна macOS 13 или новее"
                            : LoginItem.pending ? "Ждёт разрешения: Системные настройки → Основные → Объекты входа"
                            : "Служба и значок в строке меню запускаются сами",
                          isOn: m.loginItem) { on in
                    if let error = LoginItem.set(on) { m.notify("Автозапуск", error) }
                    m.loginItem = LoginItem.enabled
                }
                Row(title: "Блокировать Mac, когда уходите с устройством",
                    subtitle: "Устройство пропало со связи и не вернулось — Mac блокируется. Заметить уход сеть может до 2 минут — плюс к задержке. Не блокирует, если за Mac работают или смотрят видео.") {
                    Picker("", selection: $m.awayDevice) {
                        Text("Выключено").tag("")
                        ForEach(m.paired) { Text($0.name).tag($0.id) }
                    }
                    .labelsHidden()
                    .frame(width: 160)
                    Picker("", selection: $m.awayDelay) {
                        Text("через 30 с").tag(30)
                        Text("через 1 мин").tag(60)
                        Text("через 3 мин").tag(180)
                        Text("через 5 мин").tag(300)
                    }
                    .labelsHidden()
                    .frame(width: 120)
                    .disabled(m.awayDevice.isEmpty)
                }
                SwitchRow(title: "Горячие клавиши",
                          subtitle: Hotkeys.keys.map(\.title).joined(separator: "\n")
                            + (m.hotkeysBusy.isEmpty ? "" : "\nЗаняты другой программой: " + m.hotkeysBusy.map { String($0.prefix(3)) }.joined(separator: ", ")),
                          isOn: m.hotkeysOn) { m.hotkeysOn = $0 }
                SwitchRow(title: "Заряд устройства в строке меню",
                          subtitle: "Процент быстрого получателя рядом со значком; файлы, брошенные на значок, уходят ему", isOn: m.batteryInBar) { m.batteryInBar = $0 }
                SwitchRow(title: "Предупреждать о низком заряде",
                          subtitle: "Уведомления, когда у устройства 15 % и 5 % и оно не заряжается", last: true, isOn: m.batteryWarn) { m.batteryWarn = $0 }
            }
            Card(title: "Телефон на Mac") {
                SwitchRow(title: "Музыка телефона в «Сейчас играет»",
                          subtitle: "Что играет на телефоне — в Пункте управления Mac; кнопки и медиаклавиши управляют плеером телефона. На телефоне нужен доступ к уведомлениям для «Мостика».",
                          isOn: m.phoneMediaOn) { m.phoneMediaOn = $0 }
                Row(icon: "moon", title: "«Не беспокоить» вместе с телефоном",
                    subtitle: m.dndDenied
                        ? "Чтобы видеть «Фокус» Mac, дайте «Мостику» «Полный доступ к диску». Включается в карточке устройства."
                        : "Включается в карточке устройства. На Mac «Фокус» от телефона включают Команды «\(FocusSync.onShortcut)» и «\(FocusSync.offShortcut)» (действие «Включить/выключить фокус»); на телефоне нужен «Доступ к режиму „Не беспокоить“».") {
                    if m.dndDenied {
                        Button("Открыть") {
                            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!)
                        }
                    }
                }
                Row(icon: "phone", title: "Звонки телефона",
                    subtitle: "Входящий звонок — уведомление с «Отклонить» и «Ответить на телефоне». Включается на телефоне: «Мостик» → карточка Mac → «Звонки на …» (нужен доступ к уведомлениям).",
                    last: true) { EmptyView() }
            }
            Card(title: "Продолжить на устройстве") {
                SwitchRow(title: "Предлагать открытые PDF, видео и музыку",
                          subtitle: "Просмотр, Skim, QuickTime и VLC: устройство откроет файл с той же страницы или секунды, а вернёт — сюда. macOS один раз спросит разрешение управлять этими программами.",
                          last: true, isOn: m.continueOn) { m.continueOn = $0 }
            }
            Card(title: "Клавиатура и мышь", subtitle: "Устройство ставится к краю экрана в его карточке. Курсор, ушедший за этот край, управляет устройством без отладки; назад — обратно за край или Esc. С соседнего компьютера Esc заменяет ⌃⌥Esc.") {
                SwitchRow(title: "Общая мышь и клавиатура",
                          subtitle: "На устройстве нужна служба «Мостик · управление» (специальные возможности Android), на Mac — «Универсальный доступ» для «Мостика»",
                          last: true, isOn: m.edgeOn) { m.edgeOn = $0 }
            }
            Card(title: "Служба") {
                Row(icon: "antenna.radiowaves.left.and.right", title: "Найти устройства", subtitle: "Обновить список устройств в сети") {
                    Button("Обновить") { m.send("refresh") }
                }
                Row(icon: "bell", title: "Уведомления", subtitle: "Баннеры, звук и кнопки ответа настраиваются в системных настройках", last: true) {
                    Button("Открыть") {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.notifications")!)
                    }
                }
            }
            Card(title: "О программе") {
                Row(icon: "", title: "Мостик", subtitle: "Прямой обмен между телефоном, планшетом и компьютером в локальной сети, без облака", last: true) {
                    Link("Исходный код", destination: repoURL)
                }
            }
        }
        .navigationTitle("Настройки")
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
        ["file", "image"].contains(kind) && FileManager.default.fileExists(atPath: path) ? URL(fileURLWithPath: path) : nil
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
        Card(title: "Расположение устройств",
             subtitle: "Где стоит устройство относительно экрана Mac. Курсор, ушедший за этот край, управляет им; файл, перетащенный к краю, уходит на него.") {
            VStack(spacing: 8) {
                tile(.top)
                HStack(spacing: 8) {
                    tile(.left)
                    VStack(spacing: 2) {
                        Image(systemName: "laptopcomputer").font(.title2)
                        Text("Этот Mac").font(.headline)
                    }
                    .frame(maxWidth: .infinity, minHeight: 66)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color.accentColor.opacity(0.12)))
                    tile(.right)
                }
                tile(.bottom)
                if m.edgeDenied && !m.edgeSides.isEmpty {
                    Label("Курсор не перейдёт: нужен «Универсальный доступ» (см. «Разрешения macOS» выше)", systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundColor(.orange)
                }
            }
            .padding(12)
        }
    }

    func tile(_ side: EdgeSide) -> some View {
        let fp = m.edgeSides[side.rawValue]
        let d = fp.flatMap { m.device($0) }
        let status = d == nil ? "＋" : (d!.connected ? (m.edgeReady.contains(d!.id) ? "● " : "◐ ") : "○ ") + d!.name
        return Menu {
            Button("Никого") { if let fp = fp { m.placeEdge(fp, nil) } }
            ForEach(m.paired) { dev in
                Button(dev.name) { m.placeEdge(dev.id, side) }
            }
        } label: {
            // Меню в стиле кнопки показывает одну строку: сторона и устройство вместе.
            Text(side.title + ": " + status).lineLimit(1)
        }
        .menuStyle(.borderlessButton)
        .frame(maxWidth: 220)
        .background(RoundedRectangle(cornerRadius: 10).stroke(Color(nsColor: .separatorColor)))
        .help(d == nil ? "Выберите устройство у этого края" : "● готово · ◐ ждём устройство · ○ не на связи")
    }
}
