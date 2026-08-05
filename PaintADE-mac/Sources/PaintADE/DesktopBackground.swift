import AppKit
import ImageIO
import UniformTypeIdentifiers

struct PaintADEWallpaper {
    let filename: String
    let title: String

    var persistedName: String { "\(filename).png" }
}

enum PaintADEWallpaperCatalog {
    static let all: [PaintADEWallpaper] = [
        PaintADEWallpaper(filename: "paintade-pixel-observatory", title: "Neon-Observatorium"),
        PaintADEWallpaper(filename: "paintade-circuit-garden", title: "Circuit-Garten"),
        PaintADEWallpaper(filename: "paintade-terminal-forest", title: "Terminal-Wald"),
        PaintADEWallpaper(filename: "paintade-arcade-city", title: "Arcade-City"),
    ]

    static func wallpaper(filename: String) -> PaintADEWallpaper? {
        all.first { $0.filename == filename }
    }

    static func url(for wallpaper: PaintADEWallpaper) -> URL? {
        Bundle.main.url(
            forResource: wallpaper.filename,
            withExtension: "png",
            subdirectory: "Wallpapers"
        )
    }
}

// MARK: - Background window (full-screen primary; the agent windows float above it)

final class DesktopBackgroundWindow: NSWindow {}

// MARK: - Wallpaper compositing (off the main thread)

/// Decodes the wallpaper (EXIF-aware, pixel-size capped), aspect-fills it into
/// a screen-sized bitmap, and BAKES the legibility treatment into the image:
/// restrained scrim + bottom-weighted gradient + vignette. Glass surfaces
/// carry contrast without painting over the user's photo.
enum BackgroundRenderer {
    static func composite(
        sourceURL: URL,
        pixelSize: CGSize,
        scrimAlpha: CGFloat,
        completion: @escaping (CGImage?) -> Void
    ) {
        DispatchQueue.global(qos: .userInitiated).async {
            let image = bake(sourceURL: sourceURL, pixelSize: pixelSize, scrimAlpha: scrimAlpha)
            DispatchQueue.main.async { completion(image) }
        }
    }

    private static func bake(sourceURL: URL, pixelSize: CGSize, scrimAlpha: CGFloat) -> CGImage? {
        guard pixelSize.width > 0, pixelSize.height > 0 else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true, // honor EXIF orientation
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(pixelSize.width, pixelSize.height),
        ]
        guard let src = CGImageSourceCreateWithURL(sourceURL as CFURL, nil),
              let photo = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: Int(pixelSize.width),
                height: Int(pixelSize.height),
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else { return nil }

        // Aspect-fill (CGContext origin is bottom-left).
        let iw = CGFloat(photo.width), ih = CGFloat(photo.height)
        let scale = max(pixelSize.width / iw, pixelSize.height / ih)
        let dw = iw * scale, dh = ih * scale
        ctx.draw(photo, in: CGRect(
            x: (pixelSize.width - dw) / 2,
            y: (pixelSize.height - dh) / 2,
            width: dw,
            height: dh
        ))

        // Flat scrim.
        ctx.setFillColor(NSColor.black.withAlphaComponent(scrimAlpha).cgColor)
        ctx.fill(CGRect(origin: .zero, size: pixelSize))

        // A quiet bottom-weighted gradient. Contrast belongs in the glass
        // surfaces, not in a second black wallpaper across the canvas.
        let linear = CGGradient(
            colorsSpace: space,
            colors: [
                NSColor.black.withAlphaComponent(0.12).cgColor,
                NSColor.black.withAlphaComponent(0.03).cgColor,
            ] as CFArray,
            locations: [0, 1]
        )
        if let linear {
            ctx.drawLinearGradient(
                linear,
                start: CGPoint(x: 0, y: 0),
                end: CGPoint(x: 0, y: pixelSize.height),
                options: []
            )
        }

        // Barely-there edge falloff — keep the sky open.
        let span = max(pixelSize.width, pixelSize.height)
        let vignette = CGGradient(
            colorsSpace: space,
            colors: [
                NSColor.black.withAlphaComponent(0).cgColor,
                NSColor.black.withAlphaComponent(0.06).cgColor,
            ] as CFArray,
            locations: [0, 1]
        )
        if let vignette {
            let center = CGPoint(x: pixelSize.width / 2, y: pixelSize.height / 2)
            ctx.drawRadialGradient(
                vignette,
                startCenter: center,
                startRadius: 0,
                endCenter: center,
                endRadius: span * 0.85,
                options: []
            )
        }

        return ctx.makeImage()
    }
}

// MARK: - Background view (wallpaper layer + gradient fallback)

final class DesktopBackgroundView: NSView {
    override var isFlipped: Bool { false }

    /// Canvas gestures are intentionally handled only on empty desktop space;
    /// terminal cards keep their normal selection, drag, and scroll behavior.
    var onCanvasPan: ((NSPoint) -> Void)?
    var onCanvasMagnify: ((CGFloat) -> Void)?
    var onImageDrop: ((URL) -> Bool)?
    private var canvasViewport = CanvasViewport()

    private let imageLayer = CALayer()
    private let gridLayer = CAShapeLayer()
    private var currentImageURL: URL?
    private var rebakeWork: DispatchWorkItem?
    // Bake sequencing (main-thread only): one in-flight composite plus at
    // most one coalesced follow-up, guarded by a generation counter so a
    // stale bake can never install over a newer one (and a remove can never
    // be undone by a late completion).
    private var bakeGeneration = 0
    private var bakeInFlight = false
    private var pendingBake: (url: URL, persistName: String?)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        imageLayer.contentsGravity = .resizeAspectFill
        layer?.addSublayer(imageLayer)
        gridLayer.fillColor = nil
        gridLayer.strokeColor = NSColor.white.withAlphaComponent(0.028).cgColor
        gridLayer.lineWidth = 1
        gridLayer.contentsScale = NSScreen.main?.backingScaleFactor ?? 2
        layer?.addSublayer(gridLayer)
        setupEdgeLayers()
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.frame = bounds
        gridLayer.frame = bounds
        CATransaction.commit()
        updateGridLayer()
    }

    override var acceptsFirstResponder: Bool { true }

    func setCanvasViewport(_ viewport: CanvasViewport) {
        guard canvasViewport != viewport else { return }
        canvasViewport = viewport
        updateGridLayer()
    }

    // MARK: Run edges (under the floating cards by construction)

    /// One shape layer per edge style (each style = color + dash pattern).
    private var edgeLayers: [CanvasEdgeStyle: CAShapeLayer] = [:]
    private var runEdges: [CanvasEdge] = []

    private func setupEdgeLayers() {
        for style in CanvasEdgeStyle.allCases {
            let shape = CAShapeLayer()
            shape.fillColor = nil
            shape.strokeColor = style.color.cgColor
            shape.lineWidth = 1
            if style.dashed {
                shape.lineDashPattern = [4, 4]
            }
            shape.contentsScale = NSScreen.main?.backingScaleFactor ?? 2
            layer?.addSublayer(shape)
            edgeLayers[style] = shape
        }
    }

    /// Screen-space edges from WindowManager (projected from the real
    /// window frames); converted into view coordinates here.
    func setRunEdges(_ edges: [CanvasEdge]) {
        runEdges = edges
        updateEdgeLayers()
    }

    private func updateEdgeLayers() {
        let origin = window?.frame.origin ?? .zero
        for (style, shape) in edgeLayers {
            let path = CGMutablePath()
            for edge in runEdges where edge.style == style {
                guard let segment = CanvasEdgeGeometry.segment(from: edge.from, to: edge.to) else { continue }
                path.move(to: CGPoint(x: segment.0.x - origin.x, y: segment.0.y - origin.y))
                path.addLine(to: CGPoint(x: segment.1.x - origin.x, y: segment.1.y - origin.y))
            }
            shape.path = path
        }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        super.mouseDown(with: event)
    }

    override func scrollWheel(with event: NSEvent) {
        let delta = NSPoint(x: event.scrollingDeltaX, y: event.scrollingDeltaY)
        guard delta != .zero else { return }
        onCanvasPan?(delta)
    }

    override func magnify(with event: NSEvent) {
        guard event.magnification != 0 else { return }
        onCanvasMagnify?(event.magnification)
    }

    /// Gradient fallback — only visible while no wallpaper is installed.
    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let rect = bounds

        if imageLayer.contents == nil {
            ctx.setFillColor(Theme.bg.cgColor)
            ctx.fill(rect)

            let span = max(rect.width, rect.height)
            drawGlow(ctx, center: CGPoint(x: rect.width * 0.12, y: rect.height * 1.04), radius: span * 0.62, color: Accent.mint.color)
            drawGlow(ctx, center: CGPoint(x: rect.width * 0.88, y: -rect.height * 0.04), radius: span * 0.58, color: Accent.cyan.color)
        }
    }

    private func drawGlow(_ ctx: CGContext, center: CGPoint, radius: CGFloat, color: NSColor) {
        let colors = [
            color.withAlphaComponent(0.07).cgColor,
            color.withAlphaComponent(0).cgColor,
        ] as CFArray
        guard let gradient = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: colors,
            locations: [0, 1]
        ) else { return }
        ctx.drawRadialGradient(gradient, startCenter: center, startRadius: 0, endCenter: center, endRadius: radius, options: [])
    }

    /// A separate layer intentionally sits ABOVE the wallpaper image. Drawing
    /// the grid in `draw(_:)` would place it behind the image sublayer.
    private func updateGridLayer() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        let spacing: CGFloat = 44 * canvasViewport.zoom
        let path = CGMutablePath()
        var x = canvasViewport.offset.x.truncatingRemainder(dividingBy: spacing)
        if x > 0 { x -= spacing }
        while x <= bounds.width {
            path.move(to: CGPoint(x: x, y: 0))
            path.addLine(to: CGPoint(x: x, y: bounds.height))
            x += spacing
        }
        var y = canvasViewport.offset.y.truncatingRemainder(dividingBy: spacing)
        if y > 0 { y -= spacing }
        while y <= bounds.height {
            path.move(to: CGPoint(x: 0, y: y))
            path.addLine(to: CGPoint(x: bounds.width, y: y))
            y += spacing
        }
        gridLayer.path = path
    }

    // MARK: Wallpaper management

    static var backgroundsDirectory: URL {
        PaintADEPaths.backgroundsDirectory
    }

    var hasWallpaper: Bool { currentImageURL != nil }

    /// Persist and immediately apply the workspace brightness choice. The
    /// treatment is baked so it stays deterministic across resize/relaunch.
    func setBackgroundScrim(_ value: Double) {
        let clamped = min(max(value, 0.08), 0.38)
        AppConfig.write { $0["backgroundScrim"] = clamped }
        guard currentImageURL != nil else {
            needsDisplay = true
            return
        }
        scheduleRebake()
    }

    /// Launch: apply the persisted wallpaper if its file still exists,
    /// otherwise clear a stale config key. Decode runs off the main thread —
    /// never blocks the full-screen transition.
    func loadPersistedImage() {
        let config = AppConfig.load()
        guard let name = config.backgroundImage, !name.isEmpty else { return }
        let url = Self.backgroundsDirectory.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: url.path) else {
            NSLog("[Background] stored wallpaper missing — clearing config key")
            AppConfig.write { $0.removeValue(forKey: "backgroundImage") }
            return
        }
        compositeAndInstall(url: url, persistName: nil, scrimAlpha: config.backgroundScrim)
    }

    /// Menu / drag & drop entry point: copy to the canonical app-owned
    /// location, then composite + persist on success. (NSOpenPanel absolute
    /// paths do not survive relaunch — only the filename is stored.)
    func applyBackground(sourceURL: URL, persistName: String? = nil) {
        do {
            try FileManager.default.createDirectory(at: Self.backgroundsDirectory, withIntermediateDirectories: true)
            let ext = sourceURL.pathExtension.isEmpty ? "jpg" : sourceURL.pathExtension
            let destinationName = persistName ?? "background.\(ext)"
            let dest = Self.backgroundsDirectory.appendingPathComponent(destinationName)
            if sourceURL.standardizedFileURL != dest.standardizedFileURL {
                try? FileManager.default.removeItem(at: dest)
                try FileManager.default.copyItem(at: sourceURL, to: dest)
            }
            compositeAndInstall(url: dest, persistName: destinationName, scrimAlpha: AppConfig.load().backgroundScrim)
        } catch {
            NSLog("[Background] could not adopt wallpaper: \(error)")
            showNote("Bild konnte nicht übernommen werden.")
        }
    }

    func removeBackground() {
        bakeGeneration += 1      // invalidate any in-flight bake
        pendingBake = nil
        if let name = AppConfig.load().backgroundImage, !name.isEmpty {
            try? FileManager.default.removeItem(at: Self.backgroundsDirectory.appendingPathComponent(name))
        }
        AppConfig.write { $0.removeValue(forKey: "backgroundImage") }
        currentImageURL = nil
        crossfade(to: nil)
    }

    private func compositeAndInstall(url: URL, persistName: String?, scrimAlpha: CGFloat) {
        // At most one off-main bake at a time; a newer request coalesces into
        // a single follow-up with the latest source.
        if bakeInFlight {
            pendingBake = (url, persistName)
            return
        }
        bakeInFlight = true
        pendingBake = nil
        bakeGeneration += 1
        let gen = bakeGeneration
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let pixelSize = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        BackgroundRenderer.composite(sourceURL: url, pixelSize: pixelSize, scrimAlpha: scrimAlpha) { [weak self] image in
            guard let self else { return }
            self.bakeInFlight = false
            guard gen == self.bakeGeneration else { return } // superseded (or removed)

            if let image {
                self.currentImageURL = url
                if let persistName {
                    AppConfig.write { $0["backgroundImage"] = persistName }
                }
                self.crossfade(to: image)
            } else {
                // Only delete the fresh copy from applyBackground — never the
                // canonical file used by the launch/rebake paths.
                if persistName != nil {
                    try? FileManager.default.removeItem(at: url)
                }
                NSLog("[Background] failed to composite wallpaper (keeping source file)")
                self.showNote("Bild konnte nicht geladen werden — Gradient bleibt aktiv.")
            }

            if let pending = self.pendingBake {
                self.pendingBake = nil
                self.compositeAndInstall(url: pending.url, persistName: pending.persistName, scrimAlpha: AppConfig.load().backgroundScrim)
            }
        }
    }

    private func crossfade(to image: CGImage?) {
        let transition = CATransition()
        transition.type = .fade
        transition.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.35
        transition.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        imageLayer.add(transition, forKey: "wallpaper-fade")
        imageLayer.contents = image
        needsDisplay = true // repaint the gradient fallback underneath when nil
    }

    /// Re-composite after resize / display move (debounced; between bakes the
    /// layer's aspect-fill live-scales the stale texture).
    func scheduleRebake() {
        rebakeWork?.cancel()
        guard let url = currentImageURL else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.compositeAndInstall(url: url, persistName: nil, scrimAlpha: AppConfig.load().backgroundScrim)
        }
        rebakeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
    }

    // MARK: Drag & drop

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        // External image files only — and no decoding here (it would freeze
        // the hover), just a UTType check on the extension.
        guard sender.draggingSource == nil,
              let url = (sender.draggingPasteboard.readObjects(forClasses: [NSURL.self])?.first as? URL),
              let type = UTType(filenameExtension: url.pathExtension),
              type.conforms(to: .image)
        else { return [] }
        return .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let url = (sender.draggingPasteboard.readObjects(forClasses: [NSURL.self])?.first as? URL) else {
            return false
        }
        guard PaintADEImageArtifactStore.isImage(url) else { return false }
        return onImageDrop?(url) ?? false
    }

    // MARK: Transient note pill

    private var notePill: NSView?
    private var noteDismiss: DispatchWorkItem?

    private func showNote(_ text: String) {
        notePill?.removeFromSuperview()
        noteDismiss?.cancel()

        let label = NSTextField(labelWithString: text)
        label.font = Theme.mono(13)
        label.textColor = Theme.text
        let width = label.intrinsicContentSize.width + 28

        let pill = Theme.makeGlass(cornerRadius: 15, tintAlpha: 0.75)
        pill.frame = NSRect(
            x: (bounds.width - width) / 2,
            y: 24,
            width: width,
            height: 30
        )
        label.frame = NSRect(x: 14, y: 0, width: width - 28, height: 30)
        pill.addSubview(label)
        pill.alphaValue = 0
        addSubview(pill)
        notePill = pill

        Theme.animate(duration: 0.15, changes: {
            pill.animator().alphaValue = 1
        })
        let dismiss = DispatchWorkItem { [weak self] in
            guard let pill = self?.notePill else { return }
            Theme.animate(duration: 0.3, changes: {
                pill.animator().alphaValue = 0
            }, completion: {
                pill.removeFromSuperview()
            })
            self?.notePill = nil
        }
        noteDismiss = dismiss
        DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: dismiss)
    }
}
