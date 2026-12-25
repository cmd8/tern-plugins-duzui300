import AppKit
import ImageIO
import UniformTypeIdentifiers

struct Choice: Codable, Equatable {
    let kind: String
    var value: String?
    static let standard = Choice(kind: "default")

    static func image(at url: URL, forIcon: Bool) -> Choice? {
        guard url.isFileURL,
              (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        // Respect EXIF rotation. Keep a local copy sized for HiDPI tabs.
        for size in (forIcon ? [128] : [768, 512, 320, 192]) {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: size,
            ]
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
                  let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]),
                  data.count <= 512 * 1024 else { continue }
            return Choice(kind: "png", value: data.base64EncodedString())
        }
        return nil
    }

    var image: NSImage? {
        guard let value else { return nil }
        switch kind {
        case "png": return Data(base64Encoded: value).flatMap { NSImage(data: $0) }
        case "svg": return NSImage(data: Data(value.utf8))
        default: return nil
        }
    }
}

struct Request: Decodable {
    let name: String
    let icon: Choice?
    let background: Choice?
}

extension NSColor {
    convenience init(hex: String) {
        let rgb = Int(hex.dropFirst(), radix: 16) ?? 0
        self.init(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat(rgb >> 8 & 255) / 255,
                  blue: CGFloat(rgb & 255) / 255, alpha: 1)
    }

    var hex: String {
        let rgb = usingColorSpace(.sRGB) ?? .black
        let bytes = [rgb.redComponent, rgb.greenComponent, rgb.blueComponent].map {
            Int((min(1, max(0, $0)) * 255).rounded())
        }
        return String(format: "#%02X%02X%02X", bytes[0], bytes[1], bytes[2])
    }

    var light: Bool {
        func linear(_ c: CGFloat) -> CGFloat {
            c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(redComponent) + 0.7152 * linear(greenComponent) + 0.0722 * linear(blueComponent) > 0.18
    }
}

// Sample the same center crop used by the tab, including the opaque base
// behind transparent pixels. The two previews and the live CSS share this
// decision. Keep the artwork untouched when either ink already reads well.
struct ImageContrast: Encodable {
    let darkText: Bool
    let shade: Int
    static let fallback = ImageContrast(darkText: false, shade: 54)

    static func measure(_ image: NSImage?) -> ImageContrast {
        let width = 240, height = 32
        guard let image, image.size.width > 0, image.size.height > 0,
              let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: width * 4, bitsPerPixel: 32),
              let pixels = bitmap.bitmapData, let context = NSGraphicsContext(bitmapImageRep: bitmap)
        else { return .fallback }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        let bounds = NSRect(x: 0, y: 0, width: width, height: height)
        image.drawTabBackground(in: bounds)
        NSGraphicsContext.restoreGraphicsState()

        // Ignore isolated pinpoints. Let at least 98% of the sampled area
        // meet the title contrast target, without darkening the rest for a star.
        let count = width * height
        let tolerance = count / 50
        func readable(darkText: Bool, shade: Int) -> Bool {
            let scale = Double(100 - shade) / 25500
            let linear = (0...255).map { value -> Double in
                let c = Double(value) * scale
                return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
            }
            var missed = 0
            for i in stride(from: 0, to: count * 4, by: 4) {
                let luminance = 0.2126 * linear[Int(pixels[i])]
                    + 0.7152 * linear[Int(pixels[i + 1])] + 0.0722 * linear[Int(pixels[i + 2])]
                if darkText ? luminance < 0.21 : luminance > 0.18 {
                    missed += 1
                    if missed > tolerance { return false }
                }
            }
            return true
        }
        if readable(darkText: false, shade: 0) { return ImageContrast(darkText: false, shade: 0) }
        if readable(darkText: true, shade: 0) { return ImageContrast(darkText: true, shade: 0) }
        var low = 1, high = 54
        while low < high {
            let mid = (low + high) / 2
            if readable(darkText: false, shade: mid) { high = mid } else { low = mid + 1 }
        }
        return ImageContrast(darkText: false, shade: low)
    }
}

private extension NSImage {
    func drawTabBackground(in bounds: NSRect) {
        let scale = max(bounds.width / size.width, bounds.height / size.height)
        let w = size.width * scale, h = size.height * scale
        NSColor(hex: "#273044").setFill()
        bounds.fill()
        draw(in: NSRect(x: bounds.midX - w/2, y: bounds.midY - h/2, width: w, height: h))
    }
}

final class Preview: NSView {
    var name = ""
    var icon = Choice.standard {
        didSet { if icon != oldValue { artwork = icon.image; needsDisplay = true } }
    }
    var background = Choice.standard {
        didSet {
            if background != oldValue {
                photo = background.image
                contrast = ImageContrast.measure(photo)
                needsDisplay = true
            }
        }
    }
    private var centered = false
    private var trailing = ""
    private var artwork: NSImage?
    private var photo: NSImage?
    private var contrast = ImageContrast.fallback

    override func draw(_ dirtyRect: NSRect) {
        NSBezierPath(roundedRect: bounds, xRadius: 10, yRadius: 10).addClip()
        let kind = background.kind
        var ink = NSColor.labelColor
        if let photo, photo.size.width > 0, photo.size.height > 0 {
            photo.drawTabBackground(in: bounds)
            if contrast.shade > 0 {
                NSColor.black.withAlphaComponent(CGFloat(contrast.shade) / 100).setFill()
                bounds.fill(using: .sourceOver)
            }
            ink = contrast.darkText ? NSColor(hex: "#10131b") : .white
        } else if let hex = background.value, hex.hasPrefix("#") {
            let base = NSColor(hex: hex)
            base.setFill()
            bounds.fill()
            ink = base.light ? NSColor(hex: "#10131b") : .white
            ink.withAlphaComponent(base.light ? 0.09 : 0.13).setFill()
            switch kind {
            case "grid":
                for x in stride(from: 0, to: bounds.width, by: 10) {
                    NSRect(x: x, y: 0, width: 1, height: bounds.height).fill(using: .sourceOver)
                }
                for y in stride(from: 0, to: bounds.height, by: 10) {
                    NSRect(x: 0, y: y, width: bounds.width, height: 1).fill(using: .sourceOver)
                }
            case "stripes":
                let transform = NSAffineTransform()
                transform.rotate(byDegrees: -35)
                NSGraphicsContext.saveGraphicsState()
                transform.concat()
                for x in stride(from: -bounds.height, to: bounds.width, by: 12) {
                    NSRect(x: x, y: 0, width: 6, height: bounds.width).fill(using: .sourceOver)
                }
                NSGraphicsContext.restoreGraphicsState()
            case "dots":
                for x in stride(from: 3, to: bounds.width, by: 8) {
                    for y in stride(from: 3, to: bounds.height, by: 8) {
                        NSBezierPath(ovalIn: NSRect(x: x, y: y, width: 2.5, height: 2.5)).fill()
                    }
                }
            default: break
            }
        } else {
            NSColor.quaternaryLabelColor.setFill()
            bounds.fill()
        }
        let font = NSFont.systemFont(ofSize: 14, weight: .medium)
        let labelWidth = (name as NSString).size(withAttributes: [.font: font]).width
        let start = centered ? max(14, (bounds.width - labelWidth - 30) / 2) : 14
        let rect = NSRect(x: start, y: bounds.midY - 10, width: 20, height: 20)
        if let artwork, artwork.size.width > 0, artwork.size.height > 0 {
            let scale = min(20 / artwork.size.width, 20 / artwork.size.height)
            let w = artwork.size.width * scale, h = artwork.size.height * scale
            artwork.draw(in: NSRect(x: rect.midX - w/2, y: rect.midY - h/2, width: w, height: h))
        } else if icon.kind == "emoji", let symbol = icon.value {
            (symbol as NSString).draw(at: rect.origin, withAttributes: [.font: NSFont.systemFont(ofSize: 17)])
        } else {
            NSImage(systemSymbolName: "macwindow", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(hierarchicalColor: ink))?.draw(in: rect)
        }
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        (name as NSString).draw(in: NSRect(x: start + 30, y: bounds.midY - 9, width: bounds.width - start - 44, height: 18),
            withAttributes: [.font: font, .foregroundColor: ink, .paragraphStyle: style])
        if !trailing.isEmpty {
            style.alignment = .right
            (trailing as NSString).draw(in: NSRect(x: bounds.width - 50, y: bounds.midY - 8, width: 36, height: 16),
                withAttributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: ink, .paragraphStyle: style])
        }
    }
}

final class ImageDrop: NSButton {
    var importFile: ((URL) -> Bool)?
    private var hovering = false { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        let color = hovering || isHighlighted ? NSColor.controlAccentColor : .secondaryLabelColor
        let border = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 10, yRadius: 10)
        color.withAlphaComponent(hovering ? 0.14 : 0.04).setFill()
        border.fill()
        color.withAlphaComponent(0.6).setStroke()
        border.setLineDash([5, 4], count: 2, phase: 0)
        border.stroke()
        let caption = NSMutableParagraphStyle()
        caption.alignment = .center
        (title as NSString).draw(in: NSRect(x: 0, y: bounds.midY + 5, width: bounds.width, height: 20),
            withAttributes: [.font: NSFont.systemFont(ofSize: 13, weight: .medium),
                             .foregroundColor: NSColor.labelColor, .paragraphStyle: caption])
        let rect = NSRect(x: bounds.midX - 14, y: bounds.midY - 26, width: 28, height: 22)
        NSImage(systemSymbolName: "photo.badge.plus", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(hierarchicalColor: color))?
            .draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }

    private func file(_ sender: NSDraggingInfo) -> URL? {
        let files = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]) as? [URL]
        return files?.count == 1 ? files?.first : nil
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        hovering = sender.draggingSourceOperationMask.contains(.copy) && file(sender) != nil
        return hovering ? .copy : []
    }

    override func draggingExited(_ sender: NSDraggingInfo?) { hovering = false }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        hovering = false
        guard let url = file(sender) else { return false }
        return importFile?(url) ?? false
    }
}

final class Editor: NSObject, NSWindowDelegate, NSTextFieldDelegate {
    static let emoji = [
        "🦊","🐙","🦦","🐝","🐳","🦋","🐈","🐧",
        "🌱","🌲","🌻","🍋","🍄","🌍","🌙","☀️",
        "🚀","🛠️","🧪","📦","💡","🎯","🧭","⚡",
        "💜","🔥","🌈","🔖","📚","🎨","🎮","☕️"
    ]
    static let colors = ["#9A3555","#CA5C35","#FFE9A9","#245852","#29678D","#493775","#282E3B","#DBDDE4"]
    static let kinds = ["color", "stripes", "dots", "grid"]
    let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 400, height: 458),
                        styleMask: [.titled, .closable], backing: .buffered, defer: false)
    let preview = Preview(frame: NSRect(x: 24, y: 392, width: 352, height: 44))
    let drop = ImageDrop(frame: NSRect(x: 24, y: 256, width: 352, height: 80))
    let message = NSTextField(labelWithString: "")
    let icons = NSView(frame: NSRect(x: 24, y: 62, width: 352, height: 163))
    let fills = NSView(frame: NSRect(x: 24, y: 62, width: 352, height: 163))
    let color = NSColorWell(frame: NSRect(x: 2, y: 70, width: 42, height: 26))
    let hex = NSTextField(string: "")
    let reset = NSButton()
    let resetAll = NSButton()
    let save = NSButton()
    lazy var mode = NSSegmentedControl(labels: ["Icon", "Background"], trackingMode: .selectOne,
                                       target: self, action: #selector(refresh))
    lazy var pattern = NSSegmentedControl(labels: ["Solid", "Stripes", "Dots", "Grid"], trackingMode: .selectOne,
                                          target: self, action: #selector(useColor))
    private let initial: Request
    private let finish: ([String: Choice]) -> Void
    private var isIcon: Bool { mode.selectedSegment == 0 }
    private var changes: [String: Choice] {
        var result = [String: Choice]()
        if preview.icon != (initial.icon ?? .standard) { result["icon"] = preview.icon }
        if preview.background != (initial.background ?? .standard) { result["background"] = preview.background }
        return result
    }

    init(_ request: Request, finish: @escaping ([String: Choice]) -> Void) {
        self.initial = request
        self.finish = finish
        super.init()
        panel.title = "Tab Appearance"
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.delegate = self
        let body = panel.contentView!
        preview.name = request.name
        preview.icon = request.icon ?? .standard
        preview.background = request.background ?? .standard
        body.addSubview(preview)
        mode.frame = NSRect(x: 22, y: 349, width: 356, height: 28)
        mode.segmentDistribution = .fillEqually
        mode.selectedSegment = 0
        body.addSubview(mode)

        drop.isBordered = false
        drop.title = "Drop an image or click to choose"
        drop.target = self
        drop.action = #selector(browse)
        drop.registerForDraggedTypes([.fileURL])
        drop.importFile = { [weak self] in self?.useImage($0) ?? false }
        body.addSubview(drop)
        message.frame = NSRect(x: 24, y: 224, width: 352, height: 20)
        message.font = .systemFont(ofSize: 12, weight: .semibold)
        body.addSubview(message)
        reset.bezelStyle = .rounded
        reset.controlSize = .small
        reset.target = self
        reset.action = #selector(restore)
        body.addSubview(reset)
        body.addSubview(icons)
        body.addSubview(fills)
        for (i, symbol) in Self.emoji.enumerated() {
            let button = NSButton(title: symbol, target: self, action: #selector(choose(_:)))
            button.frame = NSRect(x: i % 8 * 44, y: 120 - i / 8 * 40, width: 44, height: 40)
            button.isBordered = false
            button.font = .systemFont(ofSize: 24)
            icons.addSubview(button)
        }
        for (i, value) in Self.colors.enumerated() {
            let button = NSButton(title: "", target: self, action: #selector(swatch(_:)))
            button.frame = NSRect(x: 5 + 44 * i, y: 115, width: 34, height: 34)
            button.isBordered = false
            button.toolTip = value
            button.setAccessibilityLabel(value)
            button.tag = i
            button.wantsLayer = true
            button.layer?.backgroundColor = NSColor(hex: value).cgColor
            button.layer?.cornerRadius = 17
            fills.addSubview(button)
        }
        let fill = request.background
        let index = Self.kinds.firstIndex(of: fill?.kind ?? "")
        color.color = NSColor(hex: index.flatMap { _ in fill?.value } ?? Self.colors[3])
        color.target = self
        color.action = #selector(useColor)
        fills.addSubview(color)
        hex.frame = NSRect(x: 54, y: 71, width: 92, height: 24)
        hex.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        hex.target = self
        hex.action = #selector(useHex)
        hex.delegate = self
        fills.addSubview(hex)
        let label = NSTextField(labelWithString: "Pattern")
        label.frame = NSRect(x: 0, y: 36, width: 100, height: 20)
        label.font = message.font
        label.textColor = .secondaryLabelColor
        fills.addSubview(label)
        pattern.frame = NSRect(x: 0, y: 5, width: 352, height: 27)
        pattern.segmentDistribution = .fillEqually
        pattern.selectedSegment = index ?? 0
        fills.addSubview(pattern)

        let cancel = NSButton()
        for (button, title, action, x, width) in [
            (resetAll, "Reset to defaults", #selector(restoreAll), 18, 148),
            (cancel, "Cancel", #selector(dismiss), 202, 84),
            (save, "Apply", #selector(commit), 294, 88)
        ] {
            button.title = title
            button.bezelStyle = .rounded
            button.target = self
            button.action = action
            button.frame = NSRect(x: x, y: 14, width: width, height: 32)
            body.addSubview(button)
        }
        cancel.keyEquivalent = "\u{1b}"
        save.keyEquivalent = "\r"
        refresh()
    }

    @objc func refresh() {
        if isIcon { color.deactivate() }
        icons.isHidden = !isIcon
        fills.isHidden = isIcon
        message.stringValue = isIcon ? "Emoji" : "Color"
        message.textColor = .secondaryLabelColor
        reset.title = isIcon ? "Use default icon" : "Use default background"
        reset.sizeToFit()
        reset.setFrameOrigin(NSPoint(x: 376 - reset.frame.width, y: 225))
        reset.isHidden = (isIcon ? preview.icon : preview.background) == .standard
        resetAll.isEnabled = preview.icon != .standard || preview.background != .standard
        save.isEnabled = !changes.isEmpty
        hex.stringValue = color.color.hex
    }

    private func showError(_ text: String) {
        reset.isHidden = true
        message.stringValue = text
        message.textColor = .systemRed
    }

    @objc func browse() {
        let open = NSOpenPanel()
        open.allowedContentTypes = [.image]
        open.canChooseDirectories = false
        open.allowsMultipleSelection = false
        open.prompt = "Use image"
        open.beginSheetModal(for: panel) { [weak self] result in
            if result == .OK, let url = open.url { _ = self?.useImage(url) }
        }
    }

    func useImage(_ url: URL) -> Bool {
        guard let image = Choice.image(at: url, forIcon: isIcon) else {
            showError("Can’t read this image. Try a PNG or JPEG.")
            return false
        }
        if isIcon { preview.icon = image } else { preview.background = image }
        refresh()
        return true
    }

    @objc func choose(_ button: NSButton) {
        preview.icon = Choice(kind: "emoji", value: button.title)
        refresh()
    }

    @objc func swatch(_ button: NSButton) {
        color.color = NSColor(hex: Self.colors[button.tag])
        useColor()
    }

    @objc func useColor() {
        preview.background = Choice(kind: Self.kinds[pattern.selectedSegment], value: color.color.hex)
        refresh()
    }

    func controlTextDidChange(_ notification: Notification) { useHex() }

    @objc func useHex() {
        let digits = hex.stringValue.uppercased().trimmingCharacters(in: .whitespaces)
        let rgb = digits.hasPrefix("#") ? String(digits.dropFirst()) : digits
        guard rgb.count == 6, rgb.allSatisfy({ $0.isHexDigit }) else {
            save.isEnabled = false
            showError("Enter six hexadecimal digits, such as #245852.")
            return
        }
        color.color = NSColor(hex: "#" + rgb)
        useColor()
    }

    private func restoreBackground() {
        color.deactivate()
        preview.background = .standard
        color.color = NSColor(hex: Self.colors[3])
        pattern.selectedSegment = 0
    }

    @objc func restore() {
        if isIcon { preview.icon = .standard } else { restoreBackground() }
        refresh()
    }

    @objc func restoreAll() {
        preview.icon = .standard
        restoreBackground()
        refresh()
    }

    @objc func dismiss() { finish([:]) }
    @objc func commit() { finish(changes) }
    func windowWillClose(_ notification: Notification) { dismiss() }
}

// Render saved artwork locally for Carly, without opening the editor or
// capturing the user's window. Both rows have the same height and center crop.
extension Preview {
    static func examples(_ request: Request) -> Data? {
        let row = Preview(frame: .zero)
        row.name = request.name
        row.icon = request.icon ?? .standard
        row.background = request.background ?? .standard
        for (item, image) in [(row.icon, row.artwork), (row.background, row.photo)]
            where ["png", "svg"].contains(item.kind) {
            guard let image, image.size.width > 0, image.size.height > 0 else { return nil }
        }
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 992, pixelsHigh: 192,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        context.cgContext.scaleBy(x: 2, y: 2)
        NSColor(hex: "#252832").setFill()
        NSRect(x: 0, y: 0, width: 496, height: 96).fill()
        for (width, y) in [(256, 54), (480, 10)] {
            NSGraphicsContext.saveGraphicsState()
            context.cgContext.translateBy(x: 8, y: CGFloat(y))
            row.centered = width == 480
            row.trailing = row.centered ? "✕" : "⌘2"
            if request.background == nil {
                // Tern supplies the actual theme. Test the mark on both extremes.
                row.background = Choice(kind: "color", value: row.centered ? "#F1F2F4" : "#343B49")
            }
            row.setFrameSize(NSSize(width: width, height: 32))
            row.draw(row.bounds)
            NSGraphicsContext.restoreGraphicsState()
        }
        if let image = row.artwork {
            let scale = min(44 / image.size.width, 44 / image.size.height)
            let width = image.size.width * scale, height = image.size.height * scale
            image.draw(in: NSRect(x: 380 - width/2, y: 70 - height/2, width: width, height: height))
        }
        return bitmap.representation(using: .png, properties: [:])
    }
}
