// Snow for macOS: powdery snow that settles on whatever is on your screen.
// A homage to "Snow 1.0" by Marcin Smereka, following how the original behaves.
import AppKit
import Metal
import QuartzCore
import ScreenCaptureKit

// MARK: - Settings

enum Settings {
    static let amounts: [(name: String, flakes: Int)] =
        [("Light", 250), ("Medium", 500), ("Heavy", 1000), ("Blizzard", 2000)]
    /// How far snow may grow from the edge it settled on, in points.
    static let depths: [(name: String, points: Int)] =
        [("Dusting", 12), ("Deep", 100), ("Bury Everything", 100_000)]

    static func register() {
        UserDefaults.standard.register(defaults: ["flakeCount": 500, "depth": 100, "wind": true, "pile": true, "ground": true,
                                                  "fullScreen": false])
    }
    static var flakes: Int {
        get { UserDefaults.standard.integer(forKey: "flakeCount") }
        set { UserDefaults.standard.set(newValue, forKey: "flakeCount") }
    }
    static var depth: Int {
        get {
            let saved = UserDefaults.standard.integer(forKey: "depth")
            return depths.map(\.points).min { abs($0 - saved) < abs($1 - saved) }!
        }
        set { UserDefaults.standard.set(newValue, forKey: "depth") }
    }
    static var wind: Bool {
        get { UserDefaults.standard.bool(forKey: "wind") }
        set { UserDefaults.standard.set(newValue, forKey: "wind") }
    }
    static var pile: Bool {
        get { UserDefaults.standard.bool(forKey: "pile") }
        set { UserDefaults.standard.set(newValue, forKey: "pile") }
    }
    static var ground: Bool {
        get { UserDefaults.standard.bool(forKey: "ground") }
        set { UserDefaults.standard.set(newValue, forKey: "ground") }
    }
    static var fullScreen: Bool {
        get { UserDefaults.standard.bool(forKey: "fullScreen") }
        set { UserDefaults.standard.set(newValue, forKey: "fullScreen") }
    }
}

// MARK: - Simulation

/// Flakes fall 2 to 4 points per tick, so this sets how fast it snows.
let ticksPerSecond = 25.0

struct Flake {
    var x, y, speed: Int
    var under: UInt32            // the colour it is covering
    var loose = false            // shaken off something; falls to the bottom and isn't replaced
    var dx = 0, dy = 0           // its last move, for drawing it between ticks
}

/// The snow on one display, on a grid of one cell per point. y grows downwards.
///
/// A flake sticks where brightness jumps between one step and the next, which finds the
/// edges of icons, text and windows alike. It also sticks to snow, so clumps grow.
final class Snowfield {
    static let powder: UInt32 = 0xDBDBFF     // settled snow
    static let white: UInt32 = 0xFFFFFF      // packed snow, and flakes in the air
    private static let none = SIMD2<Int32>(-1, -1)

    let width, height, menuBar: Int
    /// 0: bare, 1: powder, 2: packed. Whole memory pages, so the GPU can read it in place.
    let snow: UnsafeMutablePointer<UInt8>
    let snowBytes: Int
    private let screen: UnsafeMutablePointer<UInt32>      // what is on the display, without snow
    private let settled: UnsafeMutablePointer<UInt32>     // same, but ignoring slight changes
    private let changed: UnsafeMutablePointer<Bool>
    /// The two cells whose contrast each bit of snow ultimately rests on. Negative on the ground.
    private let support: UnsafeMutablePointer<SIMD2<Int32>>
    private(set) var flakes: [Flake] = []

    private var ticks = 0
    private var wind = 0
    private var contrast = 100               // how big a brightness jump catches a flake
    private var stuck = 0, falling = 0
    private var hasScreen = false
    private var started = false
    private let dunePhase = Double.random(in: 0...100)

    init(width: Int, height: Int, menuBar: Int) {
        self.width = width
        self.height = height
        self.menuBar = menuBar
        func grid<T>(_ value: T) -> UnsafeMutablePointer<T> {
            let p = UnsafeMutablePointer<T>.allocate(capacity: width * height)
            p.initialize(repeating: value, count: width * height)
            return p
        }
        let page = Int(getpagesize())
        snowBytes = (width * height + page - 1) / page * page
        snow = UnsafeMutableRawPointer.allocate(byteCount: snowBytes, alignment: page)
            .initializeMemory(as: UInt8.self, repeating: 0, count: snowBytes)
        screen = grid(0)
        settled = grid(0)
        changed = grid(false)
        support = grid(Snowfield.none)
    }

    deinit {
        UnsafeMutableRawPointer(snow).deallocate(); screen.deallocate(); settled.deallocate()
        changed.deallocate(); support.deallocate()
    }

    func clear() {
        snow.update(repeating: 0, count: width * height)
        flakes.removeAll { $0.loose }
        refreshFlakes()
    }

    /// Removes only the snow lying on the bottom of the screen.
    func clearGround() {
        for i in 0..<(width * height) where snow[i] != 0 && support[i].x < 0 { snow[i] = 0 }
        refreshFlakes()
    }

    /// Call when what's under the flakes changes, or they'd mistake the difference for an edge.
    private func refreshFlakes() {
        for i in flakes.indices { flakes[i].under = color(flakes[i].x, flakes[i].y) }
    }

    private static func brightness(_ c: UInt32) -> Int {
        Int(c >> 16 & 255) + Int(c >> 8 & 255) + Int(c & 255)
    }

    private func color(_ x: Int, _ y: Int) -> UInt32 {
        guard y >= 0, y < height else { return 0 }
        let i = y * width + x
        switch snow[i] {
        case 0: return screen[i] & 0xFFFFFF
        case 1: return Snowfield.powder
        default: return Snowfield.white
        }
    }

    // MARK: Screen contents

    /// Takes a new picture of the display. Snow falls off anything that moved or changed.
    func update(screen new: UnsafePointer<UInt32>) {
        var anyChanged = false
        // Usually little has changed, so compare blocks before looking at single cells.
        let count = width * height, block = 64
        for start in stride(from: 0, to: count, by: block) {
            let size = min(block, count - start)
            if memcmp(new + start, screen + start, size * 4) == 0 { continue }
            for i in start..<(start + size) where new[i] != screen[i] {
                let c = new[i], s = settled[i]
                screen[i] = c
                let difference = abs(Int(c >> 16 & 255) - Int(s >> 16 & 255))
                    + abs(Int(c >> 8 & 255) - Int(s >> 8 & 255)) + abs(Int(c & 255) - Int(s & 255))
                if difference > 60 {
                    settled[i] = c
                    changed[i] = true
                    anyChanged = true
                }
            }
        }
        defer { hasScreen = true }
        guard anyChanged else { return }
        if hasScreen { dropUnsupported() }
        changed.update(repeating: false, count: width * height)
        refreshFlakes()
    }

    private func dropUnsupported() {
        var room = 600 - flakes.lazy.filter(\.loose).count
        let words = UnsafeRawPointer(snow)
        for start in stride(from: 0, to: width * height, by: 8) {
            // Most of the screen is bare; skip it eight cells at a time.
            if words.load(fromByteOffset: start, as: UInt64.self) == 0 { continue }
            for i in start..<min(start + 8, width * height) where snow[i] != 0 {
                let s = support[i]
                guard s.x >= 0, changed[i] || changed[Int(s.x)] || changed[Int(s.y)] else { continue }
                snow[i] = 0
                if room > 0, Int.random(in: 0..<12) == 0 {
                    room -= 1
                    flakes.append(Flake(x: i % width, y: i / width, speed: .random(in: 2...4), under: 0, loose: true))
                }
            }
        }
    }

    // MARK: Settling

    private func put(_ x: Int, _ y: Int, _ s: SIMD2<Int32>) {
        guard x >= 0, x < width, y > menuBar, y < height else { return }
        let i = y * width + x
        snow[i] = 1
        support[i] = s
    }

    /// Uneven depth along the bottom, so it drifts rather than fills like a tank.
    private func groundLimit(_ x: Int, _ depth: Int) -> Int {
        let x = Double(x)
        let dune = 0.7 + 0.2 * sin(x * 0.006 + dunePhase) + 0.1 * sin(x * 0.017 + dunePhase * 2.3)
        return Int(Double(depth) * dune)
    }

    private func hasRoom(_ x: Int, _ y: Int, _ s: SIMD2<Int32>, _ depth: Int) -> Bool {
        if s.x < 0 { return height - y <= groundLimit(x, depth) }
        let dx = x - Int(s.x) % width, dy = y - Int(s.x) / width
        // Snow piles up; only a fringe hangs below the edge it rests on.
        let limit = dy > 0 ? depth / 6 + 2 : depth
        // Ever fewer flakes stick towards the limit, which keeps the outline ragged.
        return dy <= limit && Double(dx * dx + dy * dy) < Double(depth * depth) * .random(in: 0..<1)
    }

    private func columnTop(_ x: Int) -> Int {
        var y = height - 1
        while y > menuBar, snow[y * width + x] != 0 { y -= 1 }
        return y
    }

    /// Lands a flake on the bottom of the screen. Clumps would look like little towers on
    /// such a long flat edge, so its snow fills the lowest spots close by instead.
    private func reachGround(_ x: Int, _ depth: Int) {
        // Where drifts will be shallow, they also grow more slowly.
        guard Int.random(in: 0..<100) < groundLimit(x, 100) else { return }
        for _ in 0..<3 {
            var bestX = x, bestY = -1
            for nx in max(0, x - 4)...min(width - 1, x + 4) {
                let y = columnTop(nx)
                if y > bestY || (y == bestY && Bool.random()) { bestX = nx; bestY = y }
            }
            guard height - bestY <= groundLimit(bestX, depth) else { return }
            put(bestX, bestY, Snowfield.none)
            // Buried snow gets packed.
            let below = (bestY + 1) * width + bestX
            if bestY + 1 < height, snow[below] == 1, Bool.random() { snow[below] = 2 }
        }
    }

    // MARK: Step

    private func respawn(_ f: inout Flake) {
        f.x = .random(in: 0..<width)
        f.y = -.random(in: 0..<50)
        f.speed = .random(in: 2...4)
        f.under = 0
        f.dx = 0
        f.dy = 0
    }

    /// One tick. The amount is for a laptop-sized
    /// screen, and scales so that bigger ones snow just as thickly.
    func step(amount: Int, depth: Int, windy: Bool, piling: Bool, ground: Bool) {
        let amount = max(1, amount * width * height / 1_500_000)
        let regular = flakes.lazy.filter { !$0.loose }.count
        if regular < amount {
            for _ in regular..<amount {
                var f = Flake(x: 0, y: 0, speed: 2, under: 0)
                respawn(&f)
                // Start staggered, so the first snow doesn't arrive as a sheet.
                f.y = -.random(in: 0..<(started ? 300 : height))
                flakes.append(f)
            }
        } else if regular > amount {
            var surplus = regular - amount
            flakes.removeAll { f in
                guard surplus > 0, !f.loose else { return false }
                surplus -= 1
                return true
            }
        }
        started = true

        ticks += 1
        if ticks % 16 == 0 {
            wind += .random(in: -1...1)
            if wind > 3 { wind = 2 }
            if wind < -3 { wind = -2 }
        }
        let drift = windy ? wind : 0

        var i = 0
        while i < flakes.count {
            if advance(&flakes[i], drift: drift, depth: depth, piling: piling, ground: ground) {
                i += 1
            } else {
                flakes.swapAt(i, flakes.count - 1)
                flakes.removeLast()
            }
        }

        // Keep the share of flakes that stick within bounds, whatever is on the screen:
        // when too many do, only stronger edges catch them, and eventually not even snow.
        if stuck > 10_000 || falling > 10_000 { stuck >>= 4; falling >>= 4 }
        if falling >> 5 < stuck, contrast < 750 { contrast += 50 }
        if falling >> 7 > stuck, contrast > 60 { contrast -= 20 }
    }

    /// Returns false once a loose flake is gone.
    private func advance(_ f: inout Flake, drift: Int, depth: Int, piling: Bool, ground: Bool) -> Bool {
        let oldX = f.x, oldY = f.y, old = f.under
        f.dx = .random(in: -1...1) + drift
        f.dy = f.speed
        f.x += f.dx
        f.y += f.dy
        if f.x < 0 { f.x += width } else if f.x >= width { f.x -= width }

        let hitsDrift = (max(0, oldY + 1)..<max(0, oldY + 1, min(height, f.y + 1))).contains {
            snow[$0 * width + f.x] != 0 && support[$0 * width + f.x].x < 0
        }
        if f.y >= height || hitsDrift {
            if piling, ground { reachGround(f.x, depth) }
            if f.loose { return false }
            respawn(&f)
            return true
        }
        let now = color(f.x, f.y)
        f.under = now
        if f.loose { return true }
        // Snow stays off the menu bar and its lower edge.
        guard piling, hasScreen, oldY > menuBar else { return true }

        let above = color(f.x, f.y - 1)
        let powder = Snowfield.powder, white = Snowfield.white
        let before = Snowfield.brightness(old)
        let jump = abs(Snowfield.brightness(now) - before) > contrast && now != white
        let jumpAbove = abs(Snowfield.brightness(above) - before) > contrast && above != white
        let onSnow = (now == powder || above == powder) && contrast < 700

        if jump || jumpAbove || onSnow, old != white, Int.random(in: 0..<3) != 0 {
            guard f.speed == 4 || now != powder || above != powder else {
                falling += 1         // sinks further into the powder
                return true
            }
            let here = f.y * width + f.x, over = here - width, from = oldY * width + oldX
            let s: SIMD2<Int32>
            if snow[here] != 0 { s = support[here] }
            else if snow[over] != 0 { s = support[over] }
            else if snow[from] != 0 { s = support[from] }
            else { s = SIMD2(Int32(jump ? here : over), Int32(from)) }

            if hasRoom(f.x, f.y, s, depth) {
                put(f.x, f.y - 1, s)
                put(f.x - 1, f.y, s)
                put(f.x + 1, f.y, s)
            }
            // Full piles count too, or ever fainter edges would start catching snow.
            stuck += 1
            respawn(&f)
            return true
        }
        falling += 1
        // A flake passing through powder packs it.
        if snow[f.y * width + f.x] == 1 {
            snow[f.y * width + f.x] = 2
        }
        return true
    }
}

// MARK: - Seeing the screen

/// Ordinary windows, front to back, in global top-left coordinates.
/// Reads only positions, so it works without the Screen Recording permission.
func visibleWindows() -> [CGRect] {
    let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
    guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return [] }
    let me = Int(getpid())
    return list.compactMap { w in
        guard w[kCGWindowLayer as String] as? Int == 0,
              w[kCGWindowOwnerPID as String] as? Int != me,
              (w[kCGWindowAlpha as String] as? Double ?? 1) > 0.1,
              let dict = w[kCGWindowBounds as String] as? NSDictionary,
              let r = CGRect(dictionaryRepresentation: dict),
              r.width >= 80, r.height >= 50 else { return nil }
        return r
    }
}

/// A stand-in for a picture of the screen: plain outlined boxes where the windows are.
func windowOutlines(_ windows: [CGRect], width: Int, height: Int, origin: CGPoint) -> [UInt32] {
    var pixels = [UInt32](repeating: 0x303A48, count: width * height)
    func fill(_ r: CGRect, _ color: UInt32) {
        let x0 = max(0, Int(r.minX)), x1 = min(width, Int(r.maxX))
        guard x0 < x1 else { return }
        for y in max(0, Int(r.minY))..<max(0, Int(r.minY), min(height, Int(r.maxY))) {
            for x in x0..<x1 { pixels[y * width + x] = color }
        }
    }
    for window in windows.reversed() {
        let r = window.offsetBy(dx: -origin.x, dy: -origin.y)
        fill(r, 0x303A48)
        fill(r.insetBy(dx: 1, dy: 1), 0xC4C8CC)
    }
    return pixels
}

/// Streams small pictures of one display with the snow left out. Frames only arrive
/// when something changes; each one replaces the last in memory and goes nowhere else.
final class ScreenWatcher: NSObject, SCStreamOutput, SCStreamDelegate {
    private let display: CGDirectDisplayID
    private let width, height: Int
    private let onFrame: ([UInt32]) -> Void
    private let queue = DispatchQueue(label: "snow.screen")
    private var stream: SCStream?
    private var stopped = false
    private(set) var running = false         // main thread only

    init(display: CGDirectDisplayID, width: Int, height: Int, onFrame: @escaping ([UInt32]) -> Void) {
        self.display = display
        self.width = width
        self.height = height
        self.onFrame = onFrame
        super.init()
        start()
    }

    private func start() {
        guard !stopped, CGPreflightScreenCaptureAccess() else { return }
        Task { @MainActor in
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                // Without excluding ourselves, snow would settle on pictures of snow.
                guard let target = content.displays.first(where: { $0.displayID == display }),
                      let me = content.applications.first(where: { $0.processID == getpid() })
                else { return retry() }
                let config = SCStreamConfiguration()
                config.width = width
                config.height = height
                config.pixelFormat = kCVPixelFormatType_32BGRA
                config.colorSpaceName = CGColorSpace.sRGB
                config.showsCursor = false
                config.minimumFrameInterval = CMTime(value: 1, timescale: 10)
                let filter = SCContentFilter(display: target, excludingApplications: [me], exceptingWindows: [])
                let stream = SCStream(filter: filter, configuration: config, delegate: self)
                try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
                try await stream.startCapture()
                if stopped { return try await stream.stopCapture() }
                self.stream = stream
            } catch {
                NSLog("Snow: can't watch the screen: %@", "\(error)")
                retry()
            }
        }
    }

    private func retry() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.start() }
    }

    func stop() {
        stopped = true
        running = false
        stream?.stopCapture { _ in }
        stream = nil
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        let byUser = (error as? SCStreamError)?.code == .userStopped
        DispatchQueue.main.async {
            self.running = false
            self.stream = nil
            if !byUser { self.retry() }
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              let info = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let status = info.first?[.status] as? Int, status == SCFrameStatus.complete.rawValue,
              let image = CMSampleBufferGetImageBuffer(buffer) else { return }
        CVPixelBufferLockBaseAddress(image, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(image),
              CVPixelBufferGetWidth(image) == width, CVPixelBufferGetHeight(image) == height else { return }
        let stride = CVPixelBufferGetBytesPerRow(image)
        let (width, height) = (width, height)
        let pixels = [UInt32](unsafeUninitializedCapacity: width * height) { out, count in
            for y in 0..<height {
                memcpy(out.baseAddress! + y * width, base + y * stride, width * 4)
            }
            count = width * height
        }
        DispatchQueue.main.async {
            guard !self.stopped else { return }
            self.running = true
            self.onFrame(pixels)
        }
    }
}

// MARK: - Drawing

final class Renderer {
    private static let source = """
    #include <metal_stdlib>
    using namespace metal;
    struct Out { float4 position [[position]]; };
    static float4 place(float2 p, float2 size) {
        return float4(p.x / size.x * 2 - 1, 1 - p.y / size.y * 2, 0, 1);
    }
    vertex Out cover(uint v [[vertex_id]]) {
        return { float4(v == 1 ? 3 : -1, v == 2 ? 3 : -1, 0, 1) };
    }
    fragment float4 settled(Out in [[stage_in]], const device uchar *snow [[buffer(0)]],
                            constant float2 &grid [[buffer(1)]]) {
        uint2 p = uint2(in.position.xy / grid.y);
        uint s = snow[p.y * uint(grid.x) + p.x];
        if (s == 0) discard_fragment();
        return s == 1 ? float4(0.86, 0.86, 1, 1) : float4(1);
    }
    vertex Out flake(uint v [[vertex_id]], uint i [[instance_id]],
                     constant float4 *flakes [[buffer(0)]], constant float2 &size [[buffer(1)]]) {
        return { place(flakes[i].xy + float2(v & 1, v >> 1) * flakes[i].z, size) };
    }
    fragment float4 falling() { return float4(1); }
    """

    let layer = CAMetalLayer()
    private let device: MTLDevice
    private let commands: MTLCommandQueue
    private let field: Snowfield
    private let snow: MTLBuffer
    private let settled, falling: MTLRenderPipelineState
    private let scale: CGFloat

    init?(field: Snowfield, scale: CGFloat) {
        guard let device = MTLCreateSystemDefaultDevice(), let commands = device.makeCommandQueue() else { return nil }
        self.device = device
        self.commands = commands
        self.scale = scale
        self.field = field
        // The buffer keeps the field alive for as long as the GPU may read it.
        guard let snow = device.makeBuffer(bytesNoCopy: field.snow, length: field.snowBytes, options: .storageModeShared,
                                           deallocator: { _, _ in withExtendedLifetime(field) {} }) else { return nil }
        self.snow = snow
        do {
            let library = try device.makeLibrary(source: Renderer.source, options: nil)
            func pipeline(_ vertex: String, _ fragment: String) throws -> MTLRenderPipelineState {
                let d = MTLRenderPipelineDescriptor()
                d.vertexFunction = library.makeFunction(name: vertex)
                d.fragmentFunction = library.makeFunction(name: fragment)
                d.colorAttachments[0].pixelFormat = .bgra8Unorm
                return try device.makeRenderPipelineState(descriptor: d)
            }
            settled = try pipeline("cover", "settled")
            falling = try pipeline("flake", "falling")
        } catch {
            NSLog("Snow: %@", "\(error)")
            return nil
        }
        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.isOpaque = false
        layer.contentsScale = scale
        layer.frame = CGRect(x: 0, y: 0, width: field.width, height: field.height)
        layer.drawableSize = CGSize(width: CGFloat(field.width) * scale, height: CGFloat(field.height) * scale)
    }

    /// `progress` is how far along the current tick is, from 0 to 1.
    func draw(progress: Double) {
        guard let drawable = layer.nextDrawable(), let buffer = commands.makeCommandBuffer() else { return }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        var grid = SIMD2<Float>(Float(field.width), Float(scale))
        encoder.setRenderPipelineState(settled)
        encoder.setFragmentBuffer(snow, offset: 0, index: 0)
        encoder.setFragmentBytes(&grid, length: 8, index: 1)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)

        // Faster flakes look closer, so draw them a little bigger.
        let behind = Float(1 - progress)
        let flakes = field.flakes.map {
            SIMD4<Float>(Float($0.x) - Float($0.dx) * behind, Float($0.y) - Float($0.dy) * behind,
                         Float($0.speed) / 2, 0)
        }
        if !flakes.isEmpty, let data = device.makeBuffer(bytes: flakes, length: flakes.count * 16) {
            var size = SIMD2<Float>(Float(field.width), Float(field.height))
            encoder.setRenderPipelineState(falling)
            encoder.setVertexBuffer(data, offset: 0, index: 0)
            encoder.setVertexBytes(&size, length: 8, index: 1)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: flakes.count)
        }
        encoder.endEncoding()
        buffer.present(drawable)
        buffer.commit()
    }
}

// MARK: - Overlay

final class Overlay: NSObject {
    let field: Snowfield
    private let panel: NSPanel
    private let renderer: Renderer?
    private let origin: CGPoint              // screen's top-left in global coordinates
    private var watcher: ScreenWatcher?
    private var link: CADisplayLink?
    private var last: CFTimeInterval = 0
    private var pending: Double = 0          // ticks owed
    private var nextPoll: CFTimeInterval = 0
    private var outlined: [CGRect]?          // the windows last drawn as outlines

    init(screen: NSScreen) {
        field = makeField(for: screen)
        origin = topLeft(of: screen)
        renderer = Renderer(field: field, scale: screen.backingScaleFactor)
        panel = NSPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        super.init()
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.level = .statusBar
        updateSpaces()
        let view = NSView(frame: CGRect(origin: .zero, size: screen.frame.size))
        let host = CALayer()
        view.layer = host
        view.wantsLayer = true
        if let renderer { host.addSublayer(renderer.layer) }
        panel.contentView = view
        panel.setFrame(screen.frame, display: true)
        panel.orderFrontRegardless()

        if let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID {
            watcher = ScreenWatcher(display: id, width: field.width, height: field.height) { [weak self] pixels in
                guard let self, self.visible else { return }
                self.outlined = nil
                self.field.update(screen: pixels)
            }
        }
        link = view.displayLink(target: self, selector: #selector(tick))
        link?.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        link?.add(to: .main, forMode: .common)
    }

    /// Without .fullScreenAuxiliary, full-screen apps stay snow-free.
    func updateSpaces() {
        var behavior: NSWindow.CollectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        if Settings.fullScreen { behavior.insert(.fullScreenAuxiliary) }
        panel.collectionBehavior = behavior
    }

    /// False behind a snow-free full-screen app, whose contents shouldn't disturb the snow.
    private var visible: Bool { panel.occlusionState.contains(.visible) }

    @objc private func tick(_ link: CADisplayLink) {
        let elapsed = last == 0 ? 0 : link.timestamp - last
        last = link.timestamp
        guard visible else { return }
        if watcher?.running != true, link.timestamp >= nextPoll {
            nextPoll = link.timestamp + 0.15
            let windows = visibleWindows()
            if windows != outlined {
                outlined = windows
                field.update(screen: windowOutlines(windows, width: field.width, height: field.height, origin: origin))
            }
        }
        pending = min(4, pending + elapsed * ticksPerSecond)
        while pending >= 1 {
            pending -= 1
            field.step(amount: Settings.flakes, depth: Settings.depth, windy: Settings.wind,
                       piling: Settings.pile, ground: Settings.ground)
        }
        renderer?.draw(progress: pending)
    }

    func close() {
        watcher?.stop()
        link?.invalidate()
        panel.close()
    }
}

func topLeft(of screen: NSScreen) -> CGPoint {
    CGPoint(x: screen.frame.minX, y: NSScreen.screens[0].frame.height - screen.frame.maxY)
}

func makeField(for screen: NSScreen) -> Snowfield {
    Snowfield(width: Int(screen.frame.width), height: Int(screen.frame.height),
              menuBar: Int(screen.frame.maxY - screen.visibleFrame.maxY))
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var overlays: [Overlay] = []
    private var item: NSStatusItem!
    private var snowing = true

    func applicationDidFinishLaunching(_ notification: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "snowflake", accessibilityDescription: "Snow")
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        NotificationCenter.default.addObserver(self, selector: #selector(rebuild),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        if !CGPreflightScreenCaptureAccess() { CGRequestScreenCaptureAccess() }
        rebuild()
    }

    @objc private func rebuild() {
        overlays.forEach { $0.close() }
        overlays = snowing ? NSScreen.screens.map(Overlay.init) : []
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func add(_ title: String, _ action: Selector, on: Bool = false, tag: Int = 0) {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: "")
            i.target = self
            i.state = on ? .on : .off
            i.tag = tag
            menu.addItem(i)
        }
        add("Let It Snow", #selector(toggleSnow), on: snowing)
        if !CGPreflightScreenCaptureAccess() {
            add("Let Snow Settle on Icons and Text…", #selector(openPrivacySettings))
        }
        menu.addItem(.separator())
        for a in Settings.amounts {
            add(a.name, #selector(setAmount), on: a.flakes == Settings.flakes, tag: a.flakes)
        }
        menu.addItem(.separator())
        add("Pile Up", #selector(togglePile), on: Settings.pile)
        if Settings.pile {
            for d in Settings.depths {
                add(d.name, #selector(setDepth), on: d.points == Settings.depth, tag: d.points)
                menu.items.last?.indentationLevel = 1
            }
            add("Pile Up at the Bottom", #selector(toggleGround), on: Settings.ground)
        }
        add("Wind", #selector(toggleWind), on: Settings.wind)
        add("Snow over Full-Screen Apps", #selector(toggleFullScreen), on: Settings.fullScreen)
        add("Clear Snow", #selector(clear))
        menu.addItem(.separator())
        add("Quit Snow", #selector(quit))
    }

    @objc private func toggleSnow() { snowing.toggle(); rebuild() }
    @objc private func setAmount(_ sender: NSMenuItem) { Settings.flakes = sender.tag }
    @objc private func setDepth(_ sender: NSMenuItem) { Settings.depth = sender.tag }
    @objc private func toggleWind() { Settings.wind.toggle() }
    @objc private func togglePile() { Settings.pile.toggle(); clear() }
    @objc private func toggleFullScreen() {
        Settings.fullScreen.toggle()
        overlays.forEach { $0.updateSpaces() }
    }
    @objc private func toggleGround() {
        Settings.ground.toggle()
        if !Settings.ground { overlays.forEach { $0.field.clearGround() } }
    }
    @objc private func clear() { overlays.forEach { $0.field.clear() } }
    @objc private func quit() { NSApp.terminate(nil) }
    @objc private func openPrivacySettings() {
        NSWorkspace.shared.open(URL(string:
            "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
    }
}

// MARK: - Snapshot

/// `Snow --snapshot out.png [seconds] [picture.png]` simulates offscreen and saves the result,
/// on top of the given picture or else plain window outlines. It never captures the screen.
func snapshot(to path: String, seconds: Double, picture: String?) {
    func context(_ width: Int, _ height: Int, _ data: UnsafeMutableRawPointer) -> CGContext {
        CGContext(data: data, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                  bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
    }
    let field: Snowfield
    var pixels: [UInt32]
    if let picture {
        guard let image = NSImage(contentsOfFile: picture)?.cgImage(forProposedRect: nil, context: nil, hints: nil)
        else { print("can't read \(picture)"); exit(1) }
        field = Snowfield(width: image.width, height: image.height, menuBar: 0)
        pixels = [UInt32](repeating: 0, count: image.width * image.height)
        context(image.width, image.height, &pixels)
            .draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    } else {
        let screen = NSScreen.screens[0]
        field = makeField(for: screen)
        pixels = windowOutlines(visibleWindows(), width: field.width, height: field.height, origin: topLeft(of: screen))
    }
    field.update(screen: pixels)
    let start = Date()
    let ticks = Int(seconds * ticksPerSecond)
    for _ in 0..<ticks {
        field.step(amount: Settings.flakes, depth: Settings.depth, windy: Settings.wind, piling: true,
                   ground: Settings.ground)
    }
    let cost = Date().timeIntervalSince(start) / Double(max(1, ticks)) * 1000
    for i in pixels.indices where field.snow[i] != 0 {
        pixels[i] = field.snow[i] == 1 ? Snowfield.powder : Snowfield.white
    }
    for f in field.flakes where f.y >= 0 { pixels[f.y * field.width + f.x] = Snowfield.white }
    let image = context(field.width, field.height, &pixels).makeImage()!
    let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])!
    do { try png.write(to: URL(fileURLWithPath: path)) } catch { print(error); exit(1) }
    print(String(format: "%d ticks, %.3f ms each", ticks, cost))
}

Settings.register()
let app = NSApplication.shared
let args = CommandLine.arguments
if args.count >= 3, args[1] == "--snapshot" {
    snapshot(to: args[2], seconds: args.count > 3 ? Double(args[3]) ?? 60 : 60,
             picture: args.count > 4 ? args[4] : nil)
} else {
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
