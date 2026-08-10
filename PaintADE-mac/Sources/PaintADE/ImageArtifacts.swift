import AppKit
import Foundation
import UniformTypeIdentifiers

struct PaintADEImageArtifact: Identifiable, Equatable {
    let id: String
    let displayName: String
    let storedURL: URL
    let createdAt: Date

    var previewImage: NSImage? {
        NSImage(contentsOf: storedURL)
    }
}

private struct PersistedImageArtifact: Codable {
    let id: String
    let displayName: String
    let storedFilename: String
    let createdAt: Date
}

final class PaintADEImageArtifactStore {
    private static let maximumArtifactBytes = 25 * 1024 * 1024
    private static let maximumManifestBytes = 1 * 1024 * 1024
    private static let maximumArtifactCount = 256
    private(set) var artifacts: [PaintADEImageArtifact] = []
    var onChanged: (([PaintADEImageArtifact]) -> Void)?

    private let fileManager = FileManager.default
    private let directory: URL
    private var manifestURL: URL {
        directory.appendingPathComponent("manifest.json")
    }

    init(directory: URL = PaintADEPaths.imageArtifactsDirectory) {
        self.directory = directory
        guard !Self.isSymbolicLink(directory) else {
            PaintADELog.event("Images", "artifact directory rejected", fields: ["reason": "symlink"])
            return
        }
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            guard Self.isRealDirectory(directory) else {
                throw CocoaError(.fileReadUnknown)
            }
            try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        } catch {
            PaintADELog.failure("Images", "artifact directory unavailable", error: error)
        }
        hardenPermissions()
        load()
    }

    @discardableResult
    func ingest(sourceURL: URL) -> PaintADEImageArtifact? {
        let source = sourceURL.standardizedFileURL
        guard !Self.isSymbolicLink(source),
              Self.isRegularFile(source),
              Self.fileSize(source) <= Self.maximumArtifactBytes,
              Self.isImage(source) else {
            return nil
        }

        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            guard Self.isRealDirectory(directory),
                  artifacts.count < Self.maximumArtifactCount else { return nil }

            let id = UUID().uuidString.lowercased()
            let name = Self.safeName(source.deletingPathExtension().lastPathComponent)
            let extensionName = source.pathExtension.isEmpty ? "png" : source.pathExtension.lowercased()
            let storedFilename = "\(id)-\(name).\(extensionName)"
            let destination = directory.appendingPathComponent(storedFilename)
            try fileManager.copyItem(at: source, to: destination)
            guard Self.isRegularFile(destination),
                  !Self.isSymbolicLink(destination),
                  Self.fileSize(destination) <= Self.maximumArtifactBytes else {
                try? fileManager.removeItem(at: destination)
                return nil
            }
            do {
                try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
            } catch {
                try? fileManager.removeItem(at: destination)
                throw error
            }

            let artifact = PaintADEImageArtifact(
                id: id,
                displayName: "\(name).\(extensionName)",
                storedURL: destination,
                createdAt: Date()
            )
            artifacts.append(artifact)
            persistAndNotify()
            return artifact
        } catch {
            return nil
        }
    }

    func artifact(storedAt url: URL) -> PaintADEImageArtifact? {
        let path = url.standardizedFileURL.path
        return artifacts.first { $0.storedURL.standardizedFileURL.path == path }
    }

    func artifact(id: String) -> PaintADEImageArtifact? {
        let needle = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return nil }
        return artifacts.first { $0.id == needle }
    }

    func materializedURL(for artifact: PaintADEImageArtifact, workspace: String?) throws -> URL {
        guard let workspace, !workspace.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return artifact.storedURL
        }

        let workspaceURL = URL(fileURLWithPath: workspace, isDirectory: true)
        guard !Self.isSymbolicLink(workspaceURL), Self.isRealDirectory(workspaceURL) else {
            throw CocoaError(.fileWriteNoPermission)
        }
        let assetsDirectory = workspaceURL.appendingPathComponent("assets", isDirectory: true)
        let destinationDirectory = workspaceURL
            .appendingPathComponent("assets", isDirectory: true)
            .appendingPathComponent("paintade-images", isDirectory: true)
        guard !Self.isSymbolicLink(assetsDirectory),
              !Self.isSymbolicLink(destinationDirectory) else {
            throw CocoaError(.fileWriteNoPermission)
        }
        try fileManager.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
        guard Self.isRealDirectory(destinationDirectory) else {
            throw CocoaError(.fileWriteUnknown)
        }

        let safeID = Self.safePathComponent(String(artifact.id.prefix(16)))
        let safeDisplayName = Self.safeDisplayName(artifact.displayName)
        let destination = destinationDirectory.appendingPathComponent("\(safeID)-\(safeDisplayName)")
        guard Self.isContained(destination, in: workspaceURL),
              !Self.isSymbolicLink(destination) else {
            throw CocoaError(.fileWriteNoPermission)
        }
        var createdDestination = false
        if !fileManager.fileExists(atPath: destination.path) {
            guard !Self.isSymbolicLink(artifact.storedURL),
                  Self.isRegularFile(artifact.storedURL),
                  Self.fileSize(artifact.storedURL) <= Self.maximumArtifactBytes else {
                throw CocoaError(.fileReadNoPermission)
            }
            try fileManager.copyItem(at: artifact.storedURL, to: destination)
            createdDestination = true
        }
        guard !Self.isSymbolicLink(destination),
              Self.isRegularFile(destination),
              Self.fileSize(destination) <= Self.maximumArtifactBytes else {
            if createdDestination { try? fileManager.removeItem(at: destination) }
            throw CocoaError(.fileReadUnknown)
        }
        try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
        return destination
    }

    func remove(_ artifact: PaintADEImageArtifact) {
        artifacts.removeAll { $0.id == artifact.id }
        try? fileManager.removeItem(at: artifact.storedURL)
        persistAndNotify()
    }

    static func isImage(_ url: URL) -> Bool {
        guard let type = UTType(filenameExtension: url.pathExtension) else {
            return false
        }
        return type.conforms(to: .image)
    }

    private func load() {
        hardenPermissions()
        guard Self.isRealDirectory(directory),
              !Self.isSymbolicLink(manifestURL),
              Self.isRegularFile(manifestURL) else {
            return
        }
        guard Self.fileSize(manifestURL) <= Self.maximumManifestBytes,
              let data = try? Data(contentsOf: manifestURL),
              let records = try? JSONDecoder().decode([PersistedImageArtifact].self, from: data) else {
            return
        }
        guard records.count <= Self.maximumArtifactCount else { return }

        artifacts = records.compactMap { record in
            guard Self.isSafeStoredFilename(record.storedFilename) else { return nil }
            let storedURL = directory.appendingPathComponent(record.storedFilename)
            guard Self.isContained(storedURL, in: directory),
                  !Self.isSymbolicLink(storedURL),
                  Self.isRegularFile(storedURL),
                  Self.fileSize(storedURL) <= Self.maximumArtifactBytes else { return nil }
            return PaintADEImageArtifact(
                id: record.id,
                displayName: Self.safeDisplayName(record.displayName),
                storedURL: storedURL,
                createdAt: record.createdAt
            )
        }
    }

    private func persistAndNotify() {
        let records = artifacts.map {
            PersistedImageArtifact(
                id: $0.id,
                displayName: $0.displayName,
                storedFilename: $0.storedURL.lastPathComponent,
                createdAt: $0.createdAt
            )
        }
        if let data = try? JSONEncoder().encode(records),
           Self.isRealDirectory(directory),
           !Self.isSymbolicLink(manifestURL) {
            do {
                try data.write(to: manifestURL, options: .atomic)
                try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: manifestURL.path)
            } catch {
                PaintADELog.failure("Images", "artifact manifest unavailable", error: error)
            }
        }
        hardenPermissions()
        onChanged?(artifacts)
    }

    /// Image artifacts are PaintADE-owned private data. This intentionally
    /// touches only the artifact directory, never a delivered workspace copy.
    private func hardenPermissions() {
        guard Self.isRealDirectory(directory) else { return }
        try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let entries = (try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        for entry in entries {
            if (try? fileManager.destinationOfSymbolicLink(atPath: entry.path)) != nil { continue }
            var isDirectory = ObjCBool(false)
            guard fileManager.fileExists(atPath: entry.path, isDirectory: &isDirectory), !isDirectory.boolValue else { continue }
            try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: entry.path)
        }
    }

    private static func isSymbolicLink(_ url: URL) -> Bool {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil
    }

    private static func isRealDirectory(_ url: URL) -> Bool {
        guard !isSymbolicLink(url) else { return false }
        var isDirectory = ObjCBool(false)
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
            && isDirectory.boolValue
    }

    private static func isRegularFile(_ url: URL) -> Bool {
        guard !isSymbolicLink(url),
              let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let type = attributes[.type] as? FileAttributeType else {
            return false
        }
        return type == .typeRegular
    }

    private static func fileSize(_ url: URL) -> Int {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes?[.size] as? NSNumber)?.intValue ?? Int.max
    }

    private static func isContained(_ url: URL, in directory: URL) -> Bool {
        let directoryPath = directory.standardizedFileURL.path
        let filePath = url.standardizedFileURL.path
        return filePath.hasPrefix(directoryPath + "/")
    }

    private static func isSafeStoredFilename(_ value: String) -> Bool {
        guard !value.isEmpty,
              value != ".",
              value != "..",
              !value.contains("/"),
              !value.contains("\\"),
              !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            return false
        }
        return true
    }

    private static func safePathComponent(_ value: String) -> String {
        let scalars = value.unicodeScalars.map { scalar -> Character in
            if CharacterSet.alphanumerics.contains(scalar) || scalar == "-" || scalar == "_" {
                return Character(String(scalar))
            }
            return "-"
        }
        let result = String(scalars).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return result.isEmpty ? "image" : String(result.prefix(80))
    }

    private static func safeDisplayName(_ value: String) -> String {
        let scalars = value.unicodeScalars.map { scalar -> Character in
            if CharacterSet.alphanumerics.contains(scalar)
                || scalar == "-" || scalar == "_" || scalar == "." {
                return Character(String(scalar))
            }
            return "-"
        }
        let result = String(scalars)
            .trimmingCharacters(in: CharacterSet(charactersIn: ".-"))
        return result.isEmpty ? "image.png" : String(result.prefix(160))
    }

    private static func safeName(_ value: String) -> String {
        let scalars = value.unicodeScalars.map { scalar -> Character in
            if CharacterSet.alphanumerics.contains(scalar) || scalar == "-" || scalar == "_" {
                return Character(String(scalar))
            }
            return "-"
        }
        let name = String(scalars).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return name.isEmpty ? "image" : name
    }
}

final class PaintADEImageArtifactThumbnailView: NSView, NSDraggingSource {
    let artifact: PaintADEImageArtifact
    var isSelected = false { didSet { needsDisplay = true } }
    var onClick: ((PaintADEImageArtifact) -> Void)?
    var onDoubleClick: ((PaintADEImageArtifact) -> Void)?
    var onDelete: ((PaintADEImageArtifact) -> Void)?

    private var mouseDownPoint: NSPoint?
    private let deleteButton = NSButton()

    init(artifact: PaintADEImageArtifact) {
        self.artifact = artifact
        super.init(frame: .zero)
        wantsLayer = true
        layer?.magnificationFilter = .nearest
        layer?.minificationFilter = .nearest
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(artifact.displayName)

        deleteButton.isBordered = false
        deleteButton.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Delete image")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold))
        deleteButton.contentTintColor = Theme.text.withAlphaComponent(0.78)
        deleteButton.toolTip = "Delete image"
        deleteButton.target = self
        deleteButton.action = #selector(deleteClicked)
        deleteButton.translatesAutoresizingMaskIntoConstraints = false
        addSubview(deleteButton)
        NSLayoutConstraint.activate([
            deleteButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            deleteButton.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            deleteButton.widthAnchor.constraint(equalToConstant: 16),
            deleteButton.heightAnchor.constraint(equalToConstant: 16),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let outer = bounds.insetBy(dx: 1, dy: 1)
        (isSelected ? Accent.cyan.color.withAlphaComponent(0.30) : Theme.card.withAlphaComponent(0.72)).setFill()
        NSBezierPath(rect: outer).fill()

        let imageRect = bounds.insetBy(dx: 5, dy: 5)
        if let image = artifact.previewImage {
            let size = image.size
            let scale = min(imageRect.width / max(size.width, 1), imageRect.height / max(size.height, 1))
            let drawSize = NSSize(width: size.width * scale, height: size.height * scale)
            let drawRect = NSRect(
                x: imageRect.midX - drawSize.width / 2,
                y: imageRect.midY - drawSize.height / 2,
                width: drawSize.width,
                height: drawSize.height
            )
            image.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1)
        } else {
            NSColor.black.withAlphaComponent(0.28).setFill()
            NSBezierPath(rect: imageRect).fill()
        }

        (isSelected ? Accent.cyan.color : Theme.text.withAlphaComponent(0.24)).setStroke()
        let border = NSBezierPath(rect: outer)
        border.lineWidth = isSelected ? 2 : 1
        border.stroke()
    }

    override func mouseDown(with event: NSEvent) {
        mouseDownPoint = convert(event.locationInWindow, from: nil)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let mouseDownPoint else { return }
        let point = convert(event.locationInWindow, from: nil)
        guard hypot(point.x - mouseDownPoint.x, point.y - mouseDownPoint.y) > 4 else { return }
        self.mouseDownPoint = nil

        let item = NSPasteboardItem()
        item.setString(artifact.storedURL.absoluteString, forType: .fileURL)
        let draggingItem = NSDraggingItem(pasteboardWriter: item)
        let dragFrame = bounds.insetBy(dx: 2, dy: 2)
        draggingItem.setDraggingFrame(dragFrame, contents: artifact.previewImage ?? NSImage())
        beginDraggingSession(with: [draggingItem], event: event, source: self)
    }

    override func mouseUp(with event: NSEvent) {
        guard mouseDownPoint != nil else { return }
        mouseDownPoint = nil
        if event.clickCount >= 2 {
            onDoubleClick?(artifact)
        } else {
            onClick?(artifact)
        }
    }

    @objc private func deleteClicked() {
        onDelete?(artifact)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .copy
    }

    func ignoreModifierKeys(for session: NSDraggingSession) -> Bool {
        true
    }
}

final class PaintADEImageArtifactTrayView: NSView {
    var onSelect: ((PaintADEImageArtifact) -> Void)?
    var onPreview: ((PaintADEImageArtifact) -> Void)?
    var onDelete: ((PaintADEImageArtifact) -> Void)?
    var onClose: (() -> Void)?

    private let scrollView = NSScrollView()
    private let stackView = NSStackView()
    private let closeButton = NSButton()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.backgroundColor = Theme.card.withAlphaComponent(0.50).cgColor
        layer?.borderColor = Accent.cyan.color.withAlphaComponent(0.30).cgColor
        layer?.borderWidth = 1

        stackView.orientation = .horizontal
        stackView.alignment = .centerY
        stackView.spacing = 8
        stackView.translatesAutoresizingMaskIntoConstraints = false

        scrollView.drawsBackground = false
        scrollView.hasHorizontalScroller = true
        scrollView.hasVerticalScroller = false
        scrollView.horizontalScrollElasticity = .allowed
        scrollView.contentView.drawsBackground = false
        scrollView.documentView = stackView
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scrollView)

        closeButton.isBordered = false
        closeButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close image tray")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 9, weight: .bold))
        closeButton.contentTintColor = Theme.text.withAlphaComponent(0.68)
        closeButton.toolTip = "Close image tray"
        closeButton.target = self
        closeButton.action = #selector(closeClicked)
        closeButton.translatesAutoresizingMaskIntoConstraints = false
        addSubview(closeButton)

        // The tray collapses to a zero-height constraint while hidden. Keep
        // the internal padding constraints soft so AppKit does not emit a
        // required-constraint conflict for an intentionally collapsed tray.
        let scrollTop = scrollView.topAnchor.constraint(equalTo: topAnchor, constant: 8)
        scrollTop.priority = .defaultHigh
        let scrollBottom = scrollView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8)
        scrollBottom.priority = .defaultHigh
        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            scrollView.trailingAnchor.constraint(equalTo: closeButton.leadingAnchor, constant: -4),
            scrollTop,
            scrollBottom,
            stackView.heightAnchor.constraint(equalToConstant: 52),
            closeButton.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            closeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -5),
            closeButton.widthAnchor.constraint(equalToConstant: 20),
            closeButton.heightAnchor.constraint(equalToConstant: 20),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(artifacts: [PaintADEImageArtifact], selectedID: String?) {
        stackView.arrangedSubviews.forEach {
            stackView.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }
        for artifact in artifacts {
            let thumbnail = PaintADEImageArtifactThumbnailView(artifact: artifact)
            thumbnail.isSelected = artifact.id == selectedID
            thumbnail.onClick = { [weak self] artifact in
                self?.onSelect?(artifact)
            }
            thumbnail.onDoubleClick = { [weak self] artifact in
                self?.onPreview?(artifact)
            }
            thumbnail.onDelete = { [weak self] artifact in
                self?.onDelete?(artifact)
            }
            thumbnail.translatesAutoresizingMaskIntoConstraints = false
            stackView.addArrangedSubview(thumbnail)
            NSLayoutConstraint.activate([
                thumbnail.widthAnchor.constraint(equalToConstant: 58),
                thumbnail.heightAnchor.constraint(equalToConstant: 52),
            ])
        }
    }

    @objc private func closeClicked() {
        onClose?()
    }
}

private final class PaintADEImagePreviewDragHandle: NSView {
    override func mouseDown(with event: NSEvent) {
        window?.performDrag(with: event)
    }
}

private final class PaintADEImagePreviewResizeHandle: NSView {
    static let minimumSize = NSSize(width: 260, height: 210)
    static let maximumSize = NSSize(width: 900, height: 760)

    private var initialScreenPoint: NSPoint = .zero
    private var initialFrame: NSRect = .zero

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let b = bounds
        let path = CGMutablePath()
        path.move(to: CGPoint(x: b.maxX - 13, y: b.minY + 4))
        path.addLine(to: CGPoint(x: b.maxX - 4, y: b.minY + 13))
        path.move(to: CGPoint(x: b.maxX - 8, y: b.minY + 4))
        path.addLine(to: CGPoint(x: b.maxX - 4, y: b.minY + 8))
        ctx.setLineWidth(1.2)
        ctx.saveGState()
        ctx.translateBy(x: 0, y: -1)
        ctx.addPath(path)
        ctx.setStrokeColor(Theme.gripShadow.cgColor)
        ctx.strokePath()
        ctx.restoreGState()
        ctx.addPath(path)
        ctx.setStrokeColor(Theme.gripStroke.cgColor)
        ctx.strokePath()
    }

    override func mouseDown(with event: NSEvent) {
        initialScreenPoint = NSEvent.mouseLocation
        initialFrame = window?.frame ?? .zero
    }

    override func mouseDragged(with event: NSEvent) {
        guard let window, initialFrame.width > 0, initialFrame.height > 0 else { return }
        let current = NSEvent.mouseLocation
        let dx = current.x - initialScreenPoint.x
        let dy = current.y - initialScreenPoint.y
        let width = min(Self.maximumSize.width, max(Self.minimumSize.width, initialFrame.width + dx))
        let height = min(Self.maximumSize.height, max(Self.minimumSize.height, initialFrame.height - dy))
        let origin = NSPoint(x: initialFrame.minX, y: initialFrame.maxY - height)
        window.setFrame(
            NSRect(origin: origin, size: NSSize(width: width, height: height)),
            display: true
        )
    }
}

private final class PaintADEImagePreviewImageView: NSImageView {
    var onDoubleClick: (() -> Void)?

    override func mouseDown(with event: NSEvent) {
        if event.clickCount >= 2 {
            onDoubleClick?()
            return
        }
        super.mouseDown(with: event)
    }
}

private final class PaintADEImagePreviewScrollView: NSScrollView {
    var onMagnificationChanged: (() -> Void)?

    override func magnify(with event: NSEvent) {
        super.magnify(with: event)
        onMagnificationChanged?()
    }

    override func scrollWheel(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard flags.contains(.command) || flags.contains(.control) else {
            super.scrollWheel(with: event)
            return
        }

        let delta = event.scrollingDeltaY
        guard delta != 0 else { return }
        let factor = CGFloat(pow(1.01, Double(delta)))
        let target = min(max(magnification * factor, minMagnification), maxMagnification)
        let center = convert(event.locationInWindow, from: nil)
        setMagnification(target, centeredAt: center)
        onMagnificationChanged?()
    }

    override func layout() {
        super.layout()
        guard magnification <= minMagnification + 0.001,
              let documentView,
              contentView.bounds.width > 0,
              contentView.bounds.height > 0 else { return }
        let viewportSize = contentView.bounds.size
        guard abs(documentView.frame.width - viewportSize.width) > 0.5
                || abs(documentView.frame.height - viewportSize.height) > 0.5 else { return }
        documentView.setFrameSize(viewportSize)
    }
}

/// A small in-app image inspector. It is a child of the PaintADE workspace,
/// so it follows the app between Spaces just like the Buddy and its tray.
final class PaintADEImagePreviewPanel: NSPanel, NSWindowDelegate {
    private static let defaultSize = NSSize(width: 360, height: 286)
    private let imageScrollView = PaintADEImagePreviewScrollView()
    private let imageView = PaintADEImagePreviewImageView(frame: .zero)
    private let titleLabel = NSTextField(labelWithString: "")
    private let closeButton = NSButton()
    private let zoomOutButton = NSButton()
    private let zoomResetButton = NSButton()
    private let zoomInButton = NSButton()
    private weak var attachedParent: NSWindow?
    private var applyingAnchor = false
    private var hasCustomPosition = false

    init() {
        super.init(
            contentRect: NSRect(origin: .zero, size: Self.defaultSize),
            styleMask: [.borderless, .resizable],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isReleasedWhenClosed = false
        level = .floating
        ignoresMouseEvents = false
        collectionBehavior = [.fullScreenAuxiliary, .ignoresCycle]
        isMovableByWindowBackground = false
        minSize = PaintADEImagePreviewResizeHandle.minimumSize
        maxSize = PaintADEImagePreviewResizeHandle.maximumSize
        delegate = self

        let root = NSView(frame: NSRect(origin: .zero, size: Self.defaultSize))
        root.autoresizingMask = [.width, .height]
        root.wantsLayer = true
        root.layer?.backgroundColor = Theme.card.withAlphaComponent(0.76).cgColor
        root.layer?.borderColor = Accent.cyan.color.withAlphaComponent(0.36).cgColor
        root.layer?.borderWidth = 1
        root.layer?.cornerRadius = 14
        contentView = root

        let eyebrow = NSTextField(labelWithString: "IMAGE INSPECTOR")
        eyebrow.font = NSFont.monospacedSystemFont(ofSize: 9, weight: .semibold)
        eyebrow.textColor = Accent.cyan.color
        eyebrow.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(eyebrow)

        titleLabel.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .medium)
        titleLabel.textColor = Theme.text.withAlphaComponent(0.86)
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(titleLabel)

        let dragHandle = PaintADEImagePreviewDragHandle()
        dragHandle.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(dragHandle)

        closeButton.isBordered = false
        closeButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close preview")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold))
        closeButton.contentTintColor = Theme.text.withAlphaComponent(0.62)
        closeButton.target = self
        closeButton.action = #selector(closeClicked)
        closeButton.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(closeButton)

        configureZoomButton(zoomOutButton, title: "−", accessibilityLabel: "Zoom out", action: #selector(zoomOutClicked))
        configureZoomButton(zoomResetButton, title: "100%", accessibilityLabel: "Reset zoom", action: #selector(zoomResetClicked))
        configureZoomButton(zoomInButton, title: "+", accessibilityLabel: "Zoom in", action: #selector(zoomInClicked))
        root.addSubview(zoomOutButton)
        root.addSubview(zoomResetButton)
        root.addSubview(zoomInButton)

        imageScrollView.drawsBackground = false
        imageScrollView.borderType = .noBorder
        imageScrollView.hasHorizontalScroller = true
        imageScrollView.hasVerticalScroller = true
        imageScrollView.autohidesScrollers = true
        imageScrollView.allowsMagnification = true
        imageScrollView.minMagnification = 1
        imageScrollView.maxMagnification = 8
        imageScrollView.magnification = 1
        imageScrollView.toolTip = "Trackpad pinch or ⌘/Control scroll to zoom"
        imageScrollView.setAccessibilityLabel("Image zoom")
        imageScrollView.onMagnificationChanged = { [weak self] in
            self?.updateZoomDisplay()
        }

        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.imageAlignment = .alignCenter
        imageView.wantsLayer = true
        imageView.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.22).cgColor
        imageView.layer?.borderColor = Theme.text.withAlphaComponent(0.12).cgColor
        imageView.layer?.borderWidth = 1
        imageView.layer?.cornerRadius = 8
        imageView.setContentHuggingPriority(.defaultLow, for: .horizontal)
        imageView.setContentHuggingPriority(.defaultLow, for: .vertical)
        imageView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        imageView.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        imageView.autoresizingMask = [.width, .height]
        imageView.onDoubleClick = { [weak self] in
            self?.resetZoom()
        }
        imageScrollView.documentView = imageView
        imageScrollView.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(imageScrollView)

        let resizeHandle = PaintADEImagePreviewResizeHandle()
        resizeHandle.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(resizeHandle)

        NSLayoutConstraint.activate([
            eyebrow.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            eyebrow.topAnchor.constraint(equalTo: root.topAnchor, constant: 14),
            eyebrow.trailingAnchor.constraint(lessThanOrEqualTo: zoomOutButton.leadingAnchor, constant: -8),
            titleLabel.leadingAnchor.constraint(equalTo: eyebrow.leadingAnchor),
            titleLabel.topAnchor.constraint(equalTo: eyebrow.bottomAnchor, constant: 2),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: zoomOutButton.leadingAnchor, constant: -8),
            closeButton.topAnchor.constraint(equalTo: root.topAnchor, constant: 10),
            closeButton.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10),
            closeButton.widthAnchor.constraint(equalToConstant: 22),
            closeButton.heightAnchor.constraint(equalToConstant: 22),
            dragHandle.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            dragHandle.trailingAnchor.constraint(equalTo: zoomOutButton.leadingAnchor, constant: -4),
            dragHandle.topAnchor.constraint(equalTo: root.topAnchor),
            dragHandle.bottomAnchor.constraint(equalTo: imageScrollView.topAnchor, constant: -4),
            zoomInButton.centerYAnchor.constraint(equalTo: closeButton.centerYAnchor),
            zoomInButton.trailingAnchor.constraint(equalTo: closeButton.leadingAnchor, constant: -6),
            zoomInButton.widthAnchor.constraint(equalToConstant: 22),
            zoomInButton.heightAnchor.constraint(equalToConstant: 22),
            zoomResetButton.centerYAnchor.constraint(equalTo: zoomInButton.centerYAnchor),
            zoomResetButton.trailingAnchor.constraint(equalTo: zoomInButton.leadingAnchor, constant: -2),
            zoomResetButton.widthAnchor.constraint(equalToConstant: 46),
            zoomResetButton.heightAnchor.constraint(equalToConstant: 22),
            zoomOutButton.centerYAnchor.constraint(equalTo: zoomInButton.centerYAnchor),
            zoomOutButton.trailingAnchor.constraint(equalTo: zoomResetButton.leadingAnchor, constant: -2),
            zoomOutButton.widthAnchor.constraint(equalToConstant: 22),
            zoomOutButton.heightAnchor.constraint(equalToConstant: 22),
            imageScrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            imageScrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            imageScrollView.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 12),
            imageScrollView.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),
            resizeHandle.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            resizeHandle.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            resizeHandle.widthAnchor.constraint(equalToConstant: 26),
            resizeHandle.heightAnchor.constraint(equalToConstant: 26),
        ])
        setContentSize(Self.defaultSize)
        orderOut(nil)
    }

    func attach(to parent: NSWindow?) {
        if attachedParent === parent { return }
        hasCustomPosition = false
        orderOut(nil)
        if let attachedParent {
            attachedParent.removeChildWindow(self)
        }
        attachedParent = parent
        parent?.addChildWindow(self, ordered: .above)
        // Adding a child window can order it in immediately on macOS. Keep
        // the inspector a genuinely on-demand surface until a thumbnail is
        // double-clicked.
        orderOut(nil)
    }

    func show(artifact: PaintADEImageArtifact) {
        imageView.image = artifact.previewImage
        titleLabel.stringValue = artifact.displayName
        resetZoom()
        orderFrontRegardless()
    }

    func hide() {
        orderOut(nil)
    }

    func reanchor(near anchorFrame: NSRect? = nil) {
        guard !hasCustomPosition else { return }
        guard let parentFrame = attachedParent?.frame,
              parentFrame.width > 0,
              parentFrame.height > 0 else { return }
        let x: CGFloat
        let y: CGFloat
        if let anchorFrame {
            x = max(parentFrame.minX + 18, anchorFrame.minX - frame.width - 12)
            y = min(parentFrame.maxY - frame.height - 18, anchorFrame.maxY + 8)
        } else {
            x = max(parentFrame.minX + 18, parentFrame.maxX - frame.width - 18)
            y = parentFrame.minY + 18
        }
        applyingAnchor = true
        setFrameOrigin(NSPoint(x: x, y: y))
        applyingAnchor = false
    }

    func windowDidMove(_ notification: Notification) {
        if !applyingAnchor {
            hasCustomPosition = true
        }
    }

    private func configureZoomButton(_ button: NSButton, title: String, accessibilityLabel: String, action: Selector) {
        button.title = title
        button.isBordered = false
        button.font = NSFont.monospacedSystemFont(ofSize: 10, weight: .semibold)
        button.contentTintColor = Theme.text.withAlphaComponent(0.72)
        button.setAccessibilityLabel(accessibilityLabel)
        button.target = self
        button.action = action
        button.translatesAutoresizingMaskIntoConstraints = false
    }

    private func updateZoomDisplay() {
        let percentage = Int((imageScrollView.magnification * 100).rounded())
        zoomResetButton.title = "\(percentage)%"
    }

    private func setZoom(_ value: CGFloat) {
        let target = min(max(value, imageScrollView.minMagnification), imageScrollView.maxMagnification)
        let center = NSPoint(x: imageScrollView.bounds.midX, y: imageScrollView.bounds.midY)
        imageScrollView.setMagnification(target, centeredAt: center)
        updateZoomDisplay()
    }

    private func resetZoom() {
        setZoom(imageScrollView.minMagnification)
    }

    private func stepZoom(by direction: Int) {
        let steps: [CGFloat] = [1, 1.25, 1.5, 2, 3, 4, 6, 8]
        let current = imageScrollView.magnification
        let next: CGFloat?
        if direction > 0 {
            next = steps.first { $0 > current + 0.01 }
        } else {
            next = steps.last { $0 < current - 0.01 }
        }
        if let next {
            setZoom(next)
        }
    }

    @objc private func zoomOutClicked() {
        stepZoom(by: -1)
    }

    @objc private func zoomResetClicked() {
        resetZoom()
    }

    @objc private func zoomInClicked() {
        stepZoom(by: 1)
    }

    @objc private func closeClicked() {
        hide()
    }
}
