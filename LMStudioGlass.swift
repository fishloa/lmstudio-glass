// LMStudioWidget.swift
//
// SwiftUI reference: a frameless floating panel with native NSVisualEffectView
// vibrancy. Same widget design as the Übersicht/HTML version, but rendered with
// real Mac glass instead of CSS backdrop-filter.
//
// Build target: macOS 14+ (Sequoia recommended for the latest blur behaviour).
// Run as a small SwiftUI app — the panel sits above all other windows by
// default; toggle .level to .floating or .normal as you like.

import SwiftUI
import AppKit
import Charts

// MARK: - Live data model
//
// Stats are derived in-process from two LM Studio sources:
//
//   1. `lms log stream --stats --json` — long-lived NDJSON over stdout, fires
//      `llm.prediction.input` and `llm.prediction.output` events with timing
//      and token counts.
//   2. `GET http://127.0.0.1:1234/api/v0/models` — one-shot fetch for the
//      loaded-model identity, max context, and capabilities.
//
// No file polling, no shim — this Swift process is the consumer.

struct Stats: Equatable {
  var model: String = "—"
  var arch: String = ""
  var ctxLoaded: Int = 0
  var status: String = "idle"
  var tokPerSec: Double = 0
  var ttftSec: Double = 0
  var ctxUsed: Int = 0
  var queue: Int = 0
  var parallel: Int = 1
  var uptimeSec: Int = 0
  var issue: String?
  var callCount: Int = 0
  var recent: [Recent] = []
  var tpsHistory: [TpsPoint] = []
  var tools: [ToolCount] = []

  struct Recent: Equatable, Identifiable {
    let uuid = UUID()
    var `in`: Int
    var out: Int
    var stop: String
    var tps: Double
    var id: UUID { uuid }
  }

  struct TpsPoint: Equatable, Identifiable {
    var t: Double
    var tps: Double
    var id: Double { t }
  }

  struct ToolCount: Equatable, Identifiable {
    var name: String
    var count: Int
    var id: String { name }
  }
}

// MARK: - LM Studio NDJSON event shapes (decoder-side)

private struct LmsEnvelope: Decodable {
  let timestamp: Double
  let data: LmsData
}

private struct LmsData: Decodable {
  let type: String
  let modelIdentifier: String?
  let modelPath: String?
  let input: String?
  let output: String?
  let stats: LmsStats?
}

private struct LmsStats: Decodable {
  let stopReason: String?
  let tokensPerSecond: Double?
  let timeToFirstTokenSec: Double?
  let totalTimeSec: Double?
  let promptTokensCount: Int?
  let predictedTokensCount: Int?
  let totalTokensCount: Int?
}

private struct ApiV0Models: Decodable {
  let data: [Entry]
  struct Entry: Decodable {
    let id: String
    let arch: String?
    let publisher: String?
    let quantization: String?
    let compatibility_type: String?
    let max_context_length: Int?
    let loaded_context_length: Int?
    let state: String?
    let capabilities: [String]?
  }
}

// MARK: - Stream-driven loader

@MainActor
final class StatsLoader: ObservableObject {
  @Published var stats = Stats()

  private var streamTask: Task<Void, Never>?
  private var apiTask: Task<Void, Never>?
  private let started = Date()

  // Tool tally state. Keys are normalised tool names; reset rolling window
  // at ~200 calls so percentages stay representative.
  private var toolCounts: [String: Int] = [:]

  // Gemma's native `name{...}<tool_call|>` pattern + canonical `name{...}`.
  private static let toolNameRegex = try! NSRegularExpression(
    pattern: #"(?:^|[\s>])([a-z_][a-z0-9_]*)\{"#,
    options: []
  )

  func start() {
    Task { await fetchModels() }
    streamTask = Task.detached { [weak self] in await self?.runStream() }
    // Fire periodic uptime/status decay so the UI stays in sync between events.
    Task { @MainActor [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        self?.tick()
      }
    }
  }

  // MARK: model identity (one-shot + on-demand)

  private func fetchModels() async {
    guard let url = URL(string: "http://127.0.0.1:1234/api/v0/models"),
          let (data, _) = try? await URLSession.shared.data(from: url),
          let payload = try? JSONDecoder().decode(ApiV0Models.self, from: data) else { return }

    // Pick the first "loaded" entry; fall back to first entry.
    let pick = payload.data.first(where: { $0.state == "loaded" }) ?? payload.data.first
    guard let m = pick else { return }

    let archParts: [String] = [
      m.arch.flatMap { $0.uppercased() == "GEMMA4" ? "Gemma 4" : $0 },
      m.compatibility_type.flatMap { $0.uppercased() },
      m.quantization,
    ].compactMap { $0 }

    await MainActor.run {
      self.stats.model = m.id
      self.stats.arch = archParts.joined(separator: " · ")
      self.stats.ctxLoaded = m.loaded_context_length ?? m.max_context_length ?? 0
    }
  }

  // MARK: lms log stream subscription

  private func runStream() async {
    let proc = Process()
    proc.launchPath = "/bin/zsh"
    proc.arguments = ["-l", "-c", "lms log stream --stats --json"]
    let stdout = Pipe()
    proc.standardOutput = stdout
    proc.standardError = FileHandle(forWritingAtPath: "/dev/null") ?? FileHandle.standardError

    do { try proc.run() } catch {
      await MainActor.run { self.stats.status = "stream-error" }
      return
    }

    let handle = stdout.fileHandleForReading
    var carry = Data()
    while true {
      let chunk: Data
      do {
        chunk = try handle.read(upToCount: 4096) ?? Data()
      } catch { break }
      if chunk.isEmpty { try? await Task.sleep(nanoseconds: 50_000_000); continue }
      carry.append(chunk)
      while let nl = carry.firstIndex(of: 0x0A) {
        let line = carry[..<nl]
        carry.removeSubrange(...nl)
        if line.isEmpty { continue }
        if let env = try? JSONDecoder().decode(LmsEnvelope.self, from: Data(line)) {
          await MainActor.run { self.handle(env) }
        }
      }
    }
    proc.terminate()
  }

  // MARK: per-event handling

  private func handle(_ env: LmsEnvelope) {
    switch env.data.type {
    case "llm.prediction.input":
      stats.status = "processingPrompt"
      if let input = env.data.input {
        stats.ctxUsed = approximatePromptTokens(input)
        bumpToolsFromAssistantMessage(input)
      }

    case "llm.prediction.output":
      stats.status = "idle"
      if let s = env.data.stats {
        if let tps = s.tokensPerSecond {
          stats.tokPerSec = tps
          stats.tpsHistory.append(.init(t: Date().timeIntervalSince(started), tps: tps))
          if stats.tpsHistory.count > 60 {
            stats.tpsHistory.removeFirst(stats.tpsHistory.count - 60)
          }
        }
        if let ttft = s.timeToFirstTokenSec { stats.ttftSec = ttft }
        if let prompt = s.promptTokensCount { stats.ctxUsed = prompt }

        let outCount = s.predictedTokensCount ?? 0
        let inCount  = s.promptTokensCount ?? 0
        let stopRaw  = s.stopReason ?? "—"
        let stopPretty = mapStopReason(stopRaw)

        stats.recent.insert(
          .init(in: inCount, out: outCount, stop: stopPretty, tps: s.tokensPerSecond ?? 0),
          at: 0
        )
        if stats.recent.count > 8 { stats.recent.removeLast(stats.recent.count - 8) }
        stats.callCount += 1
      }
      stats.tools = topTools()

    default: break
    }
  }

  private func tick() {
    stats.uptimeSec = Int(Date().timeIntervalSince(started))
  }

  // MARK: tool tally

  private func bumpToolsFromAssistantMessage(_ input: String) {
    let ns = input as NSString
    let range = NSRange(location: 0, length: ns.length)
    Self.toolNameRegex.enumerateMatches(in: input, range: range) { match, _, _ in
      guard let m = match, m.numberOfRanges >= 2 else { return }
      let name = ns.substring(with: m.range(at: 1))
      // Filter ChatML/Gemma framing tokens that look like tool names.
      let blocklist: Set<String> = ["bos", "turn", "channel", "thought", "tool_call", "user", "model"]
      if blocklist.contains(name) { return }
      toolCounts[name, default: 0] += 1
    }
    // Cap rolling window so percentages stay representative.
    let total = toolCounts.values.reduce(0, +)
    if total > 200 {
      for k in toolCounts.keys { toolCounts[k] = max(1, (toolCounts[k] ?? 0) * 7 / 10) }
    }
  }

  private func topTools() -> [Stats.ToolCount] {
    let sorted = toolCounts
      .sorted { $0.value > $1.value }
      .prefix(5)
      .map { Stats.ToolCount(name: $0.key, count: $0.value) }
    return Array(sorted)
  }

  private func approximatePromptTokens(_ s: String) -> Int {
    // Very rough: ~4 chars/token. Real value comes back on the output event.
    return s.count / 4
  }

  private func mapStopReason(_ raw: String) -> String {
    switch raw {
    case "eosFound":            return "eos"
    case "tokenLimitReached":   return "tokenLimit"
    case "toolCalls":           return "tools"
    case "stopStringFound":     return "stopString"
    default:                    return raw
    }
  }
}

// MARK: - NSVisualEffectView host
//
// Real Mac vibrancy. .underWindowBackground gives the soft sandbox blur Apple
// uses in Notification Center; .hudWindow is a touch warmer.

struct VisualEffect: NSViewRepresentable {
  var material: NSVisualEffectView.Material = .underWindowBackground
  var blendingMode: NSVisualEffectView.BlendingMode = .behindWindow
  var state: NSVisualEffectView.State = .active

  func makeNSView(context: Context) -> NSVisualEffectView {
    let v = NSVisualEffectView()
    v.material = material
    v.blendingMode = blendingMode
    v.state = state
    v.isEmphasized = true
    return v
  }
  func updateNSView(_ v: NSVisualEffectView, context: Context) {
    v.material = material
    v.blendingMode = blendingMode
    v.state = state
  }
}

// MARK: - Status pill

struct StatusPill: View {
  let status: String
  private var color: Color {
    switch status {
    case "generating":         return .green
    case "processingPrompt":   return .yellow
    default:                   return .secondary
    }
  }
  var body: some View {
    HStack(spacing: 6) {
      Circle()
        .fill(color)
        .frame(width: 6, height: 6)
        .overlay(
          Circle()
            .stroke(color.opacity(0.45), lineWidth: 6)
            .scaleEffect(2)
            .opacity(0.0)
            .animation(.easeOut(duration: 1.6).repeatForever(autoreverses: false), value: status)
        )
      Text(status)
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(color)
    }
    .padding(.horizontal, 9)
    .padding(.vertical, 4)
    .background(color.opacity(0.16), in: Capsule())
  }
}

// MARK: - Tok/s sparkline (60s rolling)

struct Sparkline: View {
  let points: [Stats.TpsPoint]

  private var yMax: Double {
    max(1.0, (points.map(\.tps).max() ?? 1.0) * 1.15)
  }

  var body: some View {
    Chart(points) { p in
      AreaMark(
        x: .value("t", p.t),
        yStart: .value("y0", 0),
        yEnd: .value("y1", p.tps)
      )
      .foregroundStyle(
        LinearGradient(
          colors: [
            Color.green.opacity(0.36),
            Color.green.opacity(0.04),
          ],
          startPoint: .top,
          endPoint: .bottom
        )
      )
      .interpolationMethod(.catmullRom)

      LineMark(
        x: .value("t", p.t),
        y: .value("tps", p.tps)
      )
      .foregroundStyle(Color.green)
      .lineStyle(StrokeStyle(lineWidth: 1.5, lineCap: .round))
      .interpolationMethod(.catmullRom)

      // Last-point dot
      if let last = points.last, p.t == last.t {
        PointMark(
          x: .value("t", p.t),
          y: .value("tps", p.tps)
        )
        .symbolSize(36)
        .foregroundStyle(Color.green)
      }
    }
    .chartYScale(domain: 0...yMax)
    .chartXAxis(.hidden)
    .chartYAxis(.hidden)
    .chartPlotStyle { plot in
      plot.background(Color.clear)
    }
    .frame(height: 50)
    .animation(.easeInOut(duration: 0.4), value: points)
  }
}

// MARK: - Context-window pressure bar

struct ContextBar: View {
  let used: Int
  let loaded: Int

  private var pct: Double {
    loaded > 0 ? min(1.0, Double(used) / Double(loaded)) : 0
  }
  private var fill: Color {
    switch pct {
    case ..<0.6:  return .green
    case ..<0.85: return .yellow
    default:      return .red
    }
  }

  var body: some View {
    GeometryReader { geo in
      ZStack(alignment: .leading) {
        Capsule()
          .fill(Color.white.opacity(0.06))
        Capsule()
          .fill(
            LinearGradient(
              colors: [fill.opacity(0.85), fill],
              startPoint: .leading,
              endPoint: .trailing
            )
          )
          .frame(width: max(2, geo.size.width * pct))
          .animation(.easeInOut(duration: 0.4), value: pct)
      }
    }
    .frame(height: 4)
  }
}

// MARK: - Tool-mix donut

struct ToolDonut: View {
  let tools: [Stats.ToolCount]

  private static let palette: [Color] = [
    Color(red: 0.32, green: 0.85, blue: 0.55),  // bash — green
    Color(red: 0.45, green: 0.74, blue: 1.00),  // read — blue
    Color(red: 0.99, green: 0.77, blue: 0.36),  // write — amber
    Color(red: 0.93, green: 0.49, blue: 0.83),  // glob — pink
    Color(red: 0.65, green: 0.55, blue: 1.00),  // other — purple
  ]

  private var total: Int {
    max(1, tools.map(\.count).reduce(0, +))
  }

  private var slices: [(name: String, value: Double, color: Color)] {
    tools.enumerated().map { (i, t) in
      (t.name,
       Double(t.count) / Double(total),
       Self.palette[i % Self.palette.count])
    }
  }

  var body: some View {
    HStack(spacing: 14) {
      // Donut (Swift Charts SectorMark, inner radius for the hole)
      Chart(Array(slices.enumerated()), id: \.element.name) { (_, slice) in
        SectorMark(
          angle: .value("count", slice.value),
          innerRadius: .ratio(0.62),
          angularInset: 1.5
        )
        .cornerRadius(2)
        .foregroundStyle(slice.color)
      }
      .frame(width: 64, height: 64)
      .chartLegend(.hidden)

      // Legend
      VStack(alignment: .leading, spacing: 4) {
        ForEach(Array(slices.prefix(4).enumerated()), id: \.element.name) { (_, slice) in
          HStack(spacing: 6) {
            RoundedRectangle(cornerRadius: 1.5)
              .fill(slice.color)
              .frame(width: 7, height: 7)
            Text(slice.name)
              .font(.system(size: 11.5))
              .foregroundStyle(.primary)
            Spacer(minLength: 4)
            Text("\(Int(slice.value * 100))%")
              .font(.system(size: 11))
              .foregroundStyle(.tertiary)
              .monospacedDigit()
          }
        }
      }
    }
    .padding(.vertical, 4)
  }
}

// MARK: - Hero number

struct HeroNumber: View {
  let value: Double

  var body: some View {
    VStack(spacing: 4) {
      Text("\(Int(value))")
        .font(.system(size: 56, weight: .semibold, design: .default))
        .monospacedDigit()
        .foregroundStyle(
          LinearGradient(
            colors: [.white, Color(red: 0.79, green: 0.83, blue: 0.88)],
            startPoint: .top,
            endPoint: .bottom
          )
        )
        .contentTransition(.numericText(value: value))
        .animation(.easeInOut(duration: 0.35), value: value)
      Text("TOK / SEC")
        .font(.system(size: 11.5, weight: .regular))
        .tracking(2.0)
        .foregroundStyle(.tertiary)
    }
    .frame(maxWidth: .infinity)
    .padding(.vertical, 18)
    .background(
      RoundedRectangle(cornerRadius: 16, style: .continuous)
        .fill(Color.white.opacity(0.03))
        .overlay(
          RoundedRectangle(cornerRadius: 16, style: .continuous)
            .stroke(Color.white.opacity(0.06), lineWidth: 1)
        )
    )
  }
}

// MARK: - Stat row

struct StatRow: View {
  let key: String
  let value: AttributedString

  var body: some View {
    HStack {
      Text(key).foregroundStyle(.tertiary)
      Spacer(minLength: 8)
      Text(value).foregroundStyle(.primary)
    }
    .font(.system(size: 12))
    .monospacedDigit()
  }
}

// MARK: - Recent row

struct RecentRow: View {
  let recent: Stats.Recent

  private var indColor: Color {
    recent.stop == "tokenLimit" ? .yellow : .green
  }

  var body: some View {
    HStack(spacing: 10) {
      Circle().fill(indColor).frame(width: 6, height: 6)
      Text("\(recent.`in`) → \(recent.out)")
        .font(.system(size: 11.5))
        .monospacedDigit()
      Spacer(minLength: 4)
      Text(recent.stop)
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
      Text("\(Int(recent.tps)) t/s")
        .font(.system(size: 11))
        .foregroundStyle(.tertiary)
        .monospacedDigit()
    }
    .padding(.vertical, 6)
    .overlay(alignment: .bottom) {
      Rectangle().fill(Color.white.opacity(0.05)).frame(height: 1)
    }
  }
}

// MARK: - Widget body

struct WidgetView: View {
  @StateObject var loader = StatsLoader()

  var body: some View {
    let s = loader.stats

    VStack(alignment: .leading, spacing: 0) {
      // Header
      HStack(alignment: .top) {
        VStack(alignment: .leading, spacing: 2) {
          Text(s.model)
            .font(.system(size: 14.5, weight: .semibold))
          Text(s.arch.isEmpty ? "loading…" : "\(s.arch) · \(formatCtx(s.ctxLoaded)) ctx")
            .font(.system(size: 11.5))
            .foregroundStyle(.tertiary)
        }
        Spacer()
        StatusPill(status: s.status)
      }

      // Hero
      HeroNumber(value: s.tokPerSec)
        .padding(.top, 18)
        .padding(.bottom, 6)

      // Sparkline (60s tok/s)
      Sparkline(points: s.tpsHistory)
        .padding(.bottom, 14)

      // Stats grid
      LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
        StatRow(key: "ttft", value: muted("\(String(format: "%.2f", s.ttftSec))", suffix: "s"))
        StatRow(key: "queue", value: AttributedString("\(s.queue)"))
      }
      .padding(.bottom, 6)

      // Context window with pressure bar (full width)
      VStack(alignment: .leading, spacing: 6) {
        HStack {
          Text("ctx").foregroundStyle(.tertiary).font(.system(size: 12))
          Spacer()
          Text("\(s.ctxUsed)")
            .foregroundStyle(.primary)
            .font(.system(size: 12))
            .monospacedDigit()
          Text(" / \(s.ctxLoaded)")
            .foregroundStyle(.tertiary)
            .font(.system(size: 12))
            .monospacedDigit()
        }
        ContextBar(used: s.ctxUsed, loaded: max(1, s.ctxLoaded))
      }
      .padding(.bottom, 14)

      // Tool-mix donut + legend (only when we have data)
      if !s.tools.isEmpty {
        Text("TOOL MIX")
          .font(.system(size: 10.5))
          .tracking(1.6)
          .foregroundStyle(.tertiary)
          .padding(.bottom, 4)
        ToolDonut(tools: s.tools)
          .padding(.bottom, 14)
      }

      // Recent (collapses gracefully when empty)
      if !s.recent.isEmpty {
        Text("LAST \(min(5, s.recent.count)) REQUESTS")
          .font(.system(size: 10.5))
          .tracking(1.6)
          .foregroundStyle(.tertiary)
          .padding(.bottom, 4)

        VStack(spacing: 0) {
          ForEach(s.recent.prefix(5)) { r in
            RecentRow(recent: r)
          }
        }
      }

      // Footer
      HStack {
        if s.callCount > 0 {
          if let issue = s.issue {
            Text("\(issue) · \(s.callCount) calls").foregroundStyle(.secondary)
          } else {
            Text("\(s.callCount) calls").foregroundStyle(.secondary)
          }
        }
        Spacer()
        Text("up \(formatUptime(s.uptimeSec))").foregroundStyle(.secondary)
      }
      .font(.system(size: 10.5))
      .monospacedDigit()
      .padding(.top, 14)
    }
    .padding(22)
    .frame(width: 380)
    .background(
      ZStack {
        VisualEffect(material: .underWindowBackground)
        RoundedRectangle(cornerRadius: 22, style: .continuous)
          .fill(Color.black.opacity(0.18))
        RoundedRectangle(cornerRadius: 22, style: .continuous)
          .strokeBorder(
            LinearGradient(
              colors: [Color.white.opacity(0.16), Color.white.opacity(0.04)],
              startPoint: .top,
              endPoint: .bottom
            ),
            lineWidth: 1
          )
      }
    )
    .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
    .shadow(color: .black.opacity(0.45), radius: 30, x: 0, y: 18)
    .onAppear { loader.start() }
  }

  private func muted(_ main: String, suffix: String) -> AttributedString {
    var s = AttributedString(main)
    var t = AttributedString(suffix)
    // AttributedString takes a Color value, not a ShapeStyle, so we use a
    // tertiary-tinted Color literal (matches Color.secondary.opacity(0.55)).
    t.foregroundColor = Color(white: 1.0, opacity: 0.36)
    s.append(t)
    return s
  }

  private func formatCtx(_ n: Int) -> String {
    let f = NumberFormatter(); f.groupingSeparator = " "; f.numberStyle = .decimal
    return f.string(from: NSNumber(value: n)) ?? "\(n)"
  }

  private func formatUptime(_ s: Int) -> String {
    let m = s / 60, sec = s % 60
    return m > 0 ? "\(m)m \(sec)s" : "\(sec)s"
  }
}

// MARK: - App / floating panel host
//
// A frameless borderless panel that sits above other windows. Drag-to-move
// works because the whole window is a draggable surface (.windowStyle hidden).
//
// Note: in a real Xcode project this becomes the @main entry point. The
// attribute is omitted in this single-file snippet (a Swift script can't
// host @main alongside top-level code) — drop it into an Xcode App target
// and uncomment the // @main below.

@main
struct LMStudioWidgetApp: App {
  init() {
    // NSApp global isn't bound at App.init time — defer everything to the
    // first runloop tick once NSApplication.shared is up.
    DispatchQueue.main.async {
      // Bare CLI binaries default to .prohibited (no Dock, no window).
      // Force .regular so the window actually shows up. In a real Xcode App
      // target with Info.plist the bundle handles this automatically.
      NSApplication.shared.setActivationPolicy(.regular)
      NSApplication.shared.activate(ignoringOtherApps: true)
      for w in NSApplication.shared.windows {
        w.styleMask = [.borderless, .resizable]
        w.isOpaque = false
        w.backgroundColor = .clear
        w.hasShadow = false                  // shadow drawn by the SwiftUI body
        w.level = .floating                  // .normal to drop behind windows
        w.isMovableByWindowBackground = true
        w.collectionBehavior = [.canJoinAllSpaces, .stationary]
        w.makeKeyAndOrderFront(nil)
      }
    }
  }

  var body: some Scene {
    WindowGroup {
      WidgetView()
        .frame(width: 380, height: 520)
        .ignoresSafeArea()
    }
    .windowStyle(.hiddenTitleBar)
    .windowResizability(.contentSize)
  }
}
