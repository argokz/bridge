import AppKit
import SwiftUI

// Общий вид «Мостика»: отступы, цвета и инфографика (заряд, задержка, передачи, лента за сутки).
// Рисуем сами: Swift Charts есть только с macOS 13.

enum UI {
    static let gap: CGFloat = 8
    static let pad: CGFloat = 14
    static let radius: CGFloat = 12

    private static func color(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { a in
            let v = a.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(v >> 16 & 255) / 255, green: CGFloat(v >> 8 & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: 1)
        })
    }
    /// Ряды графиков: порядок закреплён за видом записи, различимы и при дальтонизме.
    static let series = [color(0x257de0, 0x338ced), color(0xf47230, 0xe76624), color(0x00b894, 0x00a888)]
    static let good = color(0x0aac23, 0x0aac23)
    static let warning = color(0xfbb315, 0xfbb315)
    static let critical = color(0xdc3c3d, 0xdc3c3d)
    static let track = Color.primary.opacity(0.1)
    static let card = Color(nsColor: .controlBackgroundColor)
    static let line = Color(nsColor: .separatorColor)
}

extension View {
    func cardBox() -> some View {
        background(RoundedRectangle(cornerRadius: UI.radius).fill(UI.card))
            .overlay(RoundedRectangle(cornerRadius: UI.radius).stroke(UI.line.opacity(0.6)))
    }
}

/// Устройство в кольце заряда. Без батареи (компьютер) — просто значок.
struct DeviceBadge: View {
    let d: Device
    var icon: String {
        guard isAndroid(d) else { return d.model == "macOS" ? "laptopcomputer" : "desktopcomputer" }
        return d.model.contains("TGR") || d.name.localizedCaseInsensitiveContains("план") || d.name.localizedCaseInsensitiveContains("pad") ? "ipad" : "iphone"
    }
    var color: Color { d.charging || d.battery > 25 ? UI.good : d.battery > 10 ? UI.warning : UI.critical }
    var body: some View {
        ZStack {
            Circle().fill(Color.accentColor.opacity(d.connected ? 0.1 : 0.04))
            if d.connected && d.battery >= 0 {
                Circle().stroke(UI.track, lineWidth: 4).padding(2)
                Circle().trim(from: 0, to: CGFloat(min(d.battery, 100)) / 100)
                    .stroke(color, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                    .rotationEffect(.degrees(-90)).padding(2)
            }
            Image(systemName: icon).font(.system(size: 21)).foregroundColor(d.connected ? .accentColor : .secondary)
        }
        .frame(width: 54, height: 54)
        .help(d.connected && d.battery >= 0 ? "Заряд \(d.battery) %" + (d.charging ? ", заряжается" : "") : d.model)
        .accessibilityElement()
        .accessibilityLabel(d.connected && d.battery >= 0 ? "Заряд \(d.battery) процентов" + (d.charging ? ", заряжается" : "") : d.model)
    }
}

/// Факт об устройстве: значок и короткий текст.
struct Fact: View {
    let icon: String
    let text: String
    var color: Color = .secondary
    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: icon).foregroundColor(color).imageScale(.small)
            Text(text)
        }
        .font(.callout).foregroundColor(.secondary).lineLimit(1).fixedSize()
    }
}

/// Задержка связи: последние замеры линией и словом. Меньше — лучше.
struct Latency: View {
    let now: Int
    let history: [Int]
    var word: String { now < 40 ? "быстрая связь" : now < 120 ? "обычная связь" : "медленная связь" }
    var body: some View {
        HStack(spacing: 6) {
            if history.count > 2 {
                let top = CGFloat(max(50, history.max() ?? 0))
                GeometryReader { g in
                    let step = (g.size.width - 6) / CGFloat(history.count - 1)
                    let point = { (i: Int) in CGPoint(x: 1 + CGFloat(i) * step, y: g.size.height - 3 - (g.size.height - 6) * CGFloat(history[i]) / top) }
                    Path { p in
                        p.move(to: point(0))
                        for i in 1..<history.count { p.addLine(to: point(i)) }
                    }
                    .stroke(UI.series[0], style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                    Circle().fill(UI.series[0]).frame(width: 5, height: 5).position(point(history.count - 1))
                }
                .frame(width: 54, height: 18)
            } else {
                Image(systemName: "wifi").foregroundColor(.secondary).imageScale(.small)
            }
            Text("\(now) мс").monospacedDigit()
        }
        .font(.callout).foregroundColor(.secondary).fixedSize()
        .help("Задержка \(now) мс — \(word)" + (history.count > 2 ? ". Последние замеры: от \(history.min()!) до \(history.max()!) мс" : ""))
        .accessibilityElement()
        .accessibilityLabel("Задержка \(now) миллисекунд, \(word)")
    }
}

/// Действие с устройством плиткой. on — уже идёт (показ экрана, звук): плитка закрашена.
struct Tile: View {
    let icon: String
    let title: String
    var hint = ""
    var on = false
    var busy = false
    var enabled = true
    let action: () -> Void
    @State private var over = false
    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                ZStack {
                    if busy { ProgressView().controlSize(.small) } else {
                        Image(systemName: icon).font(.system(size: 18)).foregroundColor(on ? .white : .accentColor)
                    }
                }
                .frame(height: 22)
                Text(title).font(.callout).lineLimit(1).minimumScaleFactor(0.85).foregroundColor(on ? .white : .primary)
            }
            .frame(maxWidth: .infinity).padding(.vertical, 10).padding(.horizontal, 6)
            .background(RoundedRectangle(cornerRadius: 9).fill(on ? Color.accentColor : Color.primary.opacity(over && enabled ? 0.09 : 0.045)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.45)
        .onHover { over = $0 }
        .help(hint)
        .accessibilityLabel(title)
        .accessibilityHint(hint)
    }
}

/// Подробности по нажатию на «i»: на экране остаётся короткая фраза.
struct Info: View {
    let text: String
    @State private var open = false
    var body: some View {
        Button { open.toggle() } label: { Image(systemName: "info.circle").foregroundColor(.secondary) }
            .buttonStyle(.borderless)
            .help(text)
            .accessibilityLabel("Подробнее")
            .popover(isPresented: $open, arrowEdge: .bottom) {
                Text(text).frame(width: 300, alignment: .leading).fixedSize(horizontal: false, vertical: true).padding(14)
            }
    }
}

// MARK: Передачи

/// Идущие передачи — отдельно от Model: ход файла перерисовывает только эту карточку.
final class Flow: ObservableObject {
    @Published var transfers: [Int: Transfer] = [:]
}

func bytesText(_ n: Double) -> String { ByteCountFormatter.string(fromByteCount: Int64(n), countStyle: .file) }

extension Transfer {
    /// «640 МБ из 1,1 ГБ · 24 МБ/с · ещё 19 с»
    var details: String {
        var s = "\(bytesText(done)) из \(bytesText(total))"
        guard rate > 1000, total > done else { return s }
        let left = (total - done) / rate
        s += " · \(bytesText(rate))/с · ещё " + (left < 60 ? "\(max(1, Int(left))) с" : left < 3600 ? "\(Int((left / 60).rounded())) мин" : "больше часа")
        return s
    }
}

struct TransfersCard: View {
    @EnvironmentObject var m: Model
    @ObservedObject var flow: Flow
    var body: some View {
        let list = flow.transfers.values.sorted { $0.id < $1.id }
        if !list.isEmpty {
            Card(title: "Передачи") {
                ForEach(list) { t in
                    let part = t.total > 0 ? min(1, t.done / t.total) : 0
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Image(systemName: t.incoming ? "arrow.down.circle.fill" : "arrow.up.circle.fill").foregroundColor(.accentColor)
                            Text(t.name).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Text("\(Int(part * 100)) %").monospacedDigit().foregroundColor(.secondary)
                        }
                        ProgressView(value: part)
                        Text((t.incoming ? "от " : "для ") + "«\(m.device(t.source)?.name ?? "")» · " + t.details)
                            .font(.caption).monospacedDigit().foregroundColor(.secondary)
                    }
                    .padding(UI.pad)
                    if t.id != list.last?.id { Divider().padding(.leading, UI.pad) }
                }
            }
        }
    }
}

// MARK: За сутки

/// Сколько чего прошло через «Мостик» по часам: 24 столбца, последний — текущий час.
struct DayStats: Equatable {
    static let names = ["Файлы и фото", "Ссылки и страницы", "Буфер и заметки"]
    /// [час][вид]; вид — как в names.
    var hours = [[Int]](repeating: [0, 0, 0], count: 24)
    /// Начало первого часа.
    var start = Date()
    var totals: [Int] { (0..<3).map { k in hours.reduce(0) { $0 + $1[k] } } }
    var count: Int { totals.reduce(0, +) }
    var peak: Int { hours.map { $0.reduce(0, +) }.max() ?? 0 }

    static func kind(_ i: ShelfItem) -> Int {
        i.isPhoto || ["file", "open"].contains(i.kind) ? 0 : ["link", "page"].contains(i.kind) ? 1 : 2
    }
    init(_ items: [ShelfItem], now: Date = Date()) {
        let hour = Calendar.current.dateInterval(of: .hour, for: now)?.start ?? now
        start = hour.addingTimeInterval(-23 * 3600)
        for i in items {
            let n = Int(floor(i.time.timeIntervalSince(start) / 3600))
            if (0..<24).contains(n) { hours[n][Self.kind(i)] += 1 }
        }
    }
    func label(_ h: Int) -> String {
        let from = Calendar.current.component(.hour, from: start.addingTimeInterval(Double(h) * 3600))
        return String(format: "%02d:00", from)
    }
}

struct DayCard: View {
    let stats: DayStats
    let open: () -> Void
    @State private var over: Int?

    var body: some View {
        Card(title: "За сутки", header: { Button("Лента", action: open) }) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline, spacing: 18) {
                    ForEach(0..<3, id: \.self) { k in
                        HStack(spacing: 6) {
                            RoundedRectangle(cornerRadius: 2).fill(UI.series[k]).frame(width: 10, height: 10)
                            Text("\(value(k))").font(.headline).monospacedDigit()
                            Text(DayStats.names[k]).font(.callout).foregroundColor(.secondary).lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                }
                chart.frame(height: 72)
                HStack {
                    Text(stats.label(0))
                    Spacer()
                    Text(over.map { "\(stats.label($0)) – \($0 == 23 ? "сейчас" : stats.label($0 + 1))" } ?? "наведите на час")
                        .foregroundColor(over == nil ? .secondary : .primary)
                    Spacer()
                    Text("сейчас")
                }
                .font(.caption).monospacedDigit().foregroundColor(.secondary)
            }
            .padding(UI.pad)
        }
    }
    func value(_ k: Int) -> Int { over.map { stats.hours[$0][k] } ?? stats.totals[k] }

    var chart: some View {
        GeometryReader { g in
            let slot = g.size.width / 24
            let width = min(24, slot - 4)
            let unit = (g.size.height - 1) / CGFloat(max(4, stats.peak))
            ZStack(alignment: .topLeading) {
                Canvas { c, size in
                    c.fill(Path(CGRect(x: 0, y: size.height - 1, width: size.width, height: 1)), with: .color(UI.line))
                    for h in 0..<24 {
                        let x = CGFloat(h) * slot + (slot - width) / 2
                        if over == h { c.fill(Path(CGRect(x: CGFloat(h) * slot, y: 0, width: slot, height: size.height)), with: .color(UI.track)) }
                        var y = size.height - 1
                        let top = (0..<3).last { stats.hours[h][$0] > 0 }
                        for k in 0..<3 where stats.hours[h][k] > 0 {
                            let full = CGFloat(stats.hours[h][k]) * unit
                            // 2 точки фона между частями столбца; скруглён только верх.
                            let r = CGRect(x: x, y: y - full, width: width, height: max(2, full - (k == top ? 0 : 2))).offsetBy(dx: 0, dy: k == top ? 0 : 2)
                            c.fill(k == top ? roundedTop(r, min(4, r.height, width / 2)) : Path(r), with: .color(UI.series[k]))
                            y -= full
                        }
                    }
                }
                // Область наведения — весь столбец часа, а не только закрашенная часть.
                HStack(spacing: 0) {
                    ForEach(0..<24, id: \.self) { h in
                        Rectangle().fill(Color.clear).contentShape(Rectangle())
                            .onHover { inside in if inside { over = h } else if over == h { over = nil } }
                    }
                }
            }
        }
        .accessibilityElement()
        .accessibilityLabel("За сутки: " + (0..<3).map { "\(DayStats.names[$0]) — \(stats.totals[$0])" }.joined(separator: ", "))
    }
    func roundedTop(_ r: CGRect, _ k: CGFloat) -> Path {
        Path { p in
            p.move(to: CGPoint(x: r.minX, y: r.maxY))
            p.addLine(to: CGPoint(x: r.minX, y: r.minY + k))
            p.addQuadCurve(to: CGPoint(x: r.minX + k, y: r.minY), control: CGPoint(x: r.minX, y: r.minY))
            p.addLine(to: CGPoint(x: r.maxX - k, y: r.minY))
            p.addQuadCurve(to: CGPoint(x: r.maxX, y: r.minY + k), control: CGPoint(x: r.maxX, y: r.minY))
            p.addLine(to: CGPoint(x: r.maxX, y: r.maxY))
        }
    }
}
