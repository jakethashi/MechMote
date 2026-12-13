import MetalKit
import SwiftUI

/// A measured column is immutable, including while Hold retains an older map.
final class SpectrumColumn {
  let time: Double
  let slot: Int
  let db: [Float]
  let codes: [UInt16]
  let limitedBandwidth: Bool
  let windowSeconds, endOffsetSeconds: Double
  var shortWindow: Bool { windowSeconds > 0 && windowSeconds < 0.25 }

  init(time: Double, slot: Int, db: [Float], floor: Float, ceiling: Float, windowSeconds: Double, endOffsetSeconds: Double) {
    self.time = time
    self.slot = slot
    self.db = db
    self.windowSeconds = windowSeconds
    self.endOffsetSeconds = endOffsetSeconds
    codes = db.map { level in
      if level.isNaN { return 256 }
      if !level.isFinite { return 0 }
      return UInt16(min(1, max(0, (level - floor) / (ceiling - floor))) * 255)
    }
    limitedBandwidth = codes.contains(256)
  }
}

/// A stable time grid shared by the GPU, Hold, hit testing and the software fallback.
final class SpectrumMap {
  static let height = 72, capacity = SpectrumBuffer.capacity + 4
  static let empty: Int16 = -1, gap: Int16 = -2
  // The slot and window-quality bit are shared with spectrumFragment.
  static let shortWindow: Int16 = 0x4000
  let traceID: String?
  let axis: SpectrogramTimeAxis
  let columns: [SpectrumColumn]
  let slots: [Int16]
  let origin: Double
  let measured: Int, gaps: Int, shortCount: Int
  let limitedBandwidth: Bool

  init(columns: [SpectrumColumn], axis: SpectrogramTimeAxis, availableThrough: Double, traceID: String? = nil) {
    self.traceID = traceID
    self.columns = columns
    self.axis = axis
    let step = SpectrogramTimeAxis.step
    let reference = columns.first?.time ?? 0
    let origin = reference + (floor((axis.start - reference) / step) - 1) * step
    self.origin = origin
    let count = axis.columns + Int(SpectrumPlayhead.historyAhead / step) + 5
    let first = axis.playbackPosition == nil ? reference : 0
    var slots: [Int16] = (0..<count).map { i in
      let time = origin + Double(i) * step
      return time >= first - 1e-8 && time <= availableThrough + 1e-8 ? Self.gap : Self.empty
    }
    var limited = Set<Int16>()
    for column in columns where column.codes.count == Self.height {
      // A column starts at or after the end timestamp of its measured FFT window.
      let bin = Int(ceil((column.time-origin)/step - 1e-7))
      if slots.indices.contains(bin) {
        slots[bin] = Int16(column.slot) | (column.shortWindow ? Self.shortWindow : 0)
        if column.limitedBandwidth { limited.insert(Int16(column.slot)) }
      }
    }
    self.slots = slots
    var measured = 0, gaps = 0, shortCount = 0, narrow = false
    for x in 0..<axis.columns {
      let time = axis.start + (Double(x) + 0.5) * step
      if time >= axis.start + axis.viewport(at: axis.cursor).revealed { continue }
      let bin = Int(floor((time - origin) / step))
      guard slots.indices.contains(bin) else { continue }
      if slots[bin] >= 0 {
        measured += 1
        if slots[bin] & Self.shortWindow != 0 { shortCount += 1 }
        narrow = narrow || limited.contains(slots[bin] & ~Self.shortWindow)
      }
      else if slots[bin] == Self.gap { gaps += 1 }
    }
    self.measured = measured
    self.gaps = gaps
    self.shortCount = shortCount
    limitedBandwidth = narrow
  }

  func time(at fraction: Double) -> Double {
    axis.start + min(0.999999, max(0, fraction)) * Double(axis.columns) * SpectrogramTimeAxis.step
  }

  func slot(at time: Double) -> Int16 {
    if time >= axis.start + axis.viewport(at: axis.cursor).revealed { return Self.empty }
    let bin = Int(floor((time-origin) / SpectrogramTimeAxis.step))
    guard slots.indices.contains(bin) else { return Self.empty }
    let value = slots[bin]
    return value < 0 ? value : value & ~Self.shortWindow
  }

  func uniforms(at position: Double) -> SIMD4<Float> {
    let step = SpectrogramTimeAxis.step, width = Double(axis.columns)
    let viewport = axis.viewport(at: position)
    return SIMD4(Float(width), Float(slots.count), Float((viewport.start-origin)/step), Float(viewport.revealed/step))
  }

  /// Uses the same colors and gap semantics on a system without a Metal device.
  lazy var fallbackImage: CGImage? = {
    let w = axis.columns, h = Self.height
    var rgb = [UInt8](repeating: 255, count: w*h*4)
    let bySlot = Dictionary(uniqueKeysWithValues: columns.map { ($0.slot, $0) })
    for x in 0..<w {
      let slot = slot(at: time(at: (Double(x)+0.5)/Double(w)))
      for y in 0..<h {
        let color: [UInt8]
        if let column = bySlot[Int(slot)] {
          let code = Int(column.codes[h-1-y])
          if column.shortWindow && y == h - 1 { color = [98,200,214] }
          else { color = code == 256 ? [37,46,57] : HeatScale.rgb[code] }
        } else if slot == Self.gap {
          color = y == h - 1 ? [220,178,109] : [62,72,84]
        } else { color = [10,12,21] }
        let i = (y*w+x)*4
        rgb[i] = color[0]; rgb[i+1] = color[1]; rgb[i+2] = color[2]
      }
    }
    guard let provider = CGDataProvider(data: Data(rgb) as CFData) else { return nil }
    return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w*4,
                   space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                   provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
  }()
}

struct SpectrumSurface: View {
  let map: SpectrumMap
  let channel: PlotChannel
  let active: Bool
  let clock: SpectrumPlayhead?
  var presented: ((String, PlotChannel) -> Void)?

  var body: some View {
    if let gpu = SpectrumGPU.shared {
      MetalSpectrum(gpu: gpu, map: map, channel: channel, active: active, clock: clock, presented: presented)
    } else if let image = map.fallbackImage {
      Image(decorative: image, scale: 1).resizable().interpolation(.none)
        .onChange(of: map.traceID, initial: true) { _, value in if let value { presented?(value,channel) } }
    }
  }
}

private final class SpectrumGPU {
  static let shared = SpectrumGPU()
  let device: MTLDevice, queue: MTLCommandQueue, pipeline: MTLRenderPipelineState, palette: MTLBuffer

  private init?() {
    guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
          let library = device.makeDefaultLibrary() else { return nil }
    let pipeline = MTLRenderPipelineDescriptor()
    pipeline.vertexFunction = library.makeFunction(name: "spectrumVertex")
    pipeline.fragmentFunction = library.makeFunction(name: "spectrumFragment")
    pipeline.colorAttachments[0].pixelFormat = .bgra8Unorm
    let colors = HeatScale.rgb.map { SIMD4<UInt8>($0[0], $0[1], $0[2], 255) } + [SIMD4<UInt8>(37,46,57,255)]
    guard let state = try? device.makeRenderPipelineState(descriptor: pipeline),
          let palette = device.makeBuffer(bytes: colors, length: colors.count * MemoryLayout<SIMD4<UInt8>>.stride) else { return nil }
    self.device = device; self.queue = queue; self.pipeline = state; self.palette = palette
  }
}

private struct MetalSpectrum: UIViewRepresentable {
  let gpu: SpectrumGPU
  let map: SpectrumMap
  let channel: PlotChannel
  let active: Bool
  let clock: SpectrumPlayhead?
  var presented: ((String, PlotChannel) -> Void)?

  @Environment(\.reducedLiveDetail) private var reduced

  private final class DrawableView: MTKView {
    var reduced = false { didSet { if reduced != oldValue { setNeedsLayout() } } }
    override func layoutSubviews() {
      super.layoutSubviews()
      let scale = (window?.screen.scale ?? contentScaleFactor) * (reduced ? 0.5 : 1)
      let size = CGSize(width: max(1, (bounds.width * scale).rounded()), height: max(1, (bounds.height * scale).rounded()))
      if size != drawableSize { drawableSize = size }
    }
  }

  func makeCoordinator() -> Renderer { Renderer(gpu, channel: channel) }

  func makeUIView(context: Context) -> MTKView {
    StreamTrace.log("create-metal channel=\(channel.rawValue)")
    let view = DrawableView(frame: .zero, device: gpu.device)
    view.autoResizeDrawable = false
    view.colorPixelFormat = .bgra8Unorm
    view.clearColor = MTLClearColor(red: 10/255, green: 12/255, blue: 21/255, alpha: 1)
    view.isUserInteractionEnabled = false
    view.isPaused = true
    view.preferredFramesPerSecond = 60
    view.delegate = context.coordinator
    return view
  }

  func updateUIView(_ view: MTKView, context: Context) {
    (view as? DrawableView)?.reduced = reduced
    view.preferredFramesPerSecond = reduced ? 30 : 60
    context.coordinator.presented = presented
    context.coordinator.update(view, map: map, active: active, clock: clock)
  }

  static func dismantleUIView(_ view: MTKView, coordinator: Renderer) {
    view.isPaused = true
    view.delegate = nil
  }

  final class Renderer: NSObject, MTKViewDelegate {
    // A page is exclusively owned by the CPU or one pending GPU command. A busy GPU
    // skips a display refresh without blocking acquisition or the UI thread.
    private final class Page {
      let buffer: MTLBuffer
      let available = DispatchSemaphore(value: 1)
      var resident = [SpectrumColumn?](repeating: nil, count: SpectrumMap.capacity)
      weak var uploaded: SpectrumMap?

      init?(_ device: MTLDevice) {
        let size = SpectrumMap.capacity * SpectrumMap.height * MemoryLayout<UInt16>.stride
        guard let buffer = device.makeBuffer(length: size, options: .storageModeShared) else { return nil }
        self.buffer = buffer
      }

      func upload(_ map: SpectrumMap) {
        guard uploaded !== map else { return }
        for column in map.columns where !column.codes.isEmpty && resident[column.slot] !== column {
          column.codes.withUnsafeBytes { bytes in
            buffer.contents().advanced(by: column.slot * SpectrumMap.height * 2)
              .copyMemory(from: bytes.baseAddress!, byteCount: bytes.count)
          }
          resident[column.slot] = column
        }
        uploaded = map
      }
    }

    private let gpu: SpectrumGPU, pages: [Page]
    private var target: SpectrumMap?
    private var active = false
    private var clock: SpectrumPlayhead?

    var presented: ((String, PlotChannel) -> Void)?
    private let channel: PlotChannel
    private var confirmedID: String?
    private let trace: PresentationTrace?
    private var lastDraw = 0.0, lastCommit = 0.0
    init(_ gpu: SpectrumGPU, channel: PlotChannel) {
      self.channel = channel
      self.gpu = gpu
      trace = StreamTrace.enabled ? PresentationTrace(channel) : nil
      pages = (0..<3).compactMap { _ in Page(gpu.device) }
    }

    func update(_ view: MTKView, map: SpectrumMap, active: Bool, clock: SpectrumPlayhead?) {
      guard target !== map || active != self.active || clock != self.clock else { return }
      if let trace, active != self.active || (clock == nil) != (self.clock == nil) {
        StreamTrace.log("renderer channel=\(trace.channel.rawValue) active=\(active) clock=\(clock != nil)")
      }
      target = map
      self.active = active
      self.clock = clock
      view.isPaused = !active
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
      if active { view.isPaused = false }
    }

    func draw(in view: MTKView) {
      if let trace {
        let now = CACurrentMediaTime()
        if lastDraw > 0 && now - lastDraw > 0.25 {
          StreamTrace.log("draw-resumed channel=\(trace.channel.rawValue) sinceDraw=\(now-lastDraw) sinceCommit=\(now-lastCommit) scene=\(view.window?.windowScene?.activationState.rawValue ?? -2) mode=\(RunLoop.current.currentMode?.rawValue ?? "none")")
        }
        lastDraw = now
      }
      guard active, let map = target, let page = pages.first(where: { $0.available.wait(timeout: .now()) == .success }) else { return }
      guard let pass = view.currentRenderPassDescriptor, let drawable = view.currentDrawable,
            let cmd = gpu.queue.makeCommandBuffer(), let encoder = cmd.makeRenderCommandEncoder(descriptor: pass) else {
        page.available.signal()
        return
      }
      page.upload(map)
      let position = clock?.position(at: SpectrumPlayhead.now) ?? map.axis.cursor
      var uniforms = map.uniforms(at: position)
      encoder.setRenderPipelineState(gpu.pipeline)
      encoder.setFragmentBuffer(page.buffer, offset: 0, index: 0)
      map.slots.withUnsafeBytes { encoder.setFragmentBytes($0.baseAddress!, length: $0.count, index: 1) }
      encoder.setFragmentBuffer(gpu.palette, offset: 0, index: 2)
      encoder.setFragmentBytes(&uniforms, length: MemoryLayout.size(ofValue: uniforms), index: 3)
      encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
      encoder.endEncoding()
      if let trace {
        let gaps = map.gaps, measured = map.measured
        let submitted = CACurrentMediaTime()
        if lastCommit > 0 && submitted - lastCommit > 0.25 {
          StreamTrace.log("submit-resumed channel=\(trace.channel.rawValue) sinceCommit=\(submitted-lastCommit) prepare=\(submitted-lastDraw)")
        }
        lastCommit = submitted
        #if targetEnvironment(simulator)
        // The iOS simulator lacks Metal drawable presentation timestamps.
        // Label GPU completion separately from frames actually presented on the phone.
        cmd.addCompletedHandler { command in
          trace.record(time: command.gpuEndTime, cursor: position, gaps: gaps, measured: measured)
        }
        #else
        drawable.addPresentedHandler { shown in
          guard shown.presentedTime > 0 else { return }
          if let id = map.traceID { StreamTrace.log("replay-present id=\(id) channel=\(trace.channel.rawValue) cursor=\(position) at=\(shown.presentedTime) measured=\(measured) gaps=\(gaps)") }
          trace.record(time: shown.presentedTime, cursor: position, gaps: gaps, measured: measured)
        }
        #endif
      }
      if let id = map.traceID, id != confirmedID, presented != nil {
        let updatePresentation: @MainActor @Sendable (Bool) -> Void = { [weak self, weak view] visible in
          guard let self, self.confirmedID != id, self.active, self.target?.traceID == id else { return }
          if visible {
            self.confirmedID = id
            self.presented?(id,self.channel)
          } else if view?.window != nil {
            // A discarded drawable cannot acknowledge a paused seek. Re-submit the current map.
            view?.isPaused = false
          }
        }
        let acknowledge: @Sendable (Bool) -> Void = { visible in
          DispatchQueue.main.async { updatePresentation(visible) }
        }
        #if targetEnvironment(simulator)
        cmd.addCompletedHandler { acknowledge($0.status == .completed) }
        #else
        drawable.addPresentedHandler { acknowledge($0.presentedTime > 0) }
        #endif
      }
      cmd.present(drawable)
      cmd.addCompletedHandler { _ in page.available.signal() }
      cmd.commit()
      if position >= (clock?.limit ?? position) { view.isPaused = true }
    }
  }
}

private final class PresentationTrace: @unchecked Sendable {
  let channel: PlotChannel
  private let lock = NSLock()
  private var previous = 0.0, previousCursor = 0.0, reportAt = 0.0
  private var maxInterval = 0.0, stillTime = 0.0, maxStill = 0.0, count = 0
  init(_ channel: PlotChannel) { self.channel = channel }

  func record(time: Double, cursor: Double, gaps: Int, measured: Int) {
    lock.lock()
    defer { lock.unlock() }
    guard time > previous else { return }
    if previous > 0 {
      let interval = time - previous
      maxInterval = max(maxInterval, interval)
      stillTime = abs(cursor - previousCursor) < 0.00001 ? stillTime + interval : 0
      maxStill = max(maxStill, stillTime)
    } else { reportAt = time }
    previous = time
    previousCursor = cursor
    count += 1
    guard time - reportAt >= 1 else { return }
    #if targetEnvironment(simulator)
    let stage = "gpu-complete"
    #else
    let stage = "present"
    #endif
    StreamTrace.log("\(stage) channel=\(channel.rawValue) fps=\(Double(count)/(time-reportAt)) maxInterval=\(maxInterval) maxStill=\(maxStill) cursor=\(cursor) gaps=\(gaps) measured=\(measured)")
    count = 0; maxInterval = 0; maxStill = 0; reportAt = time
  }
}
