import AppKit

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
func treatment(_ left: String, _ right: String) -> ImageContrast {
    let svg = """
    <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 240 32">
    <rect width="240" height="32" fill="\(left)"/>
    <rect x="120" width="120" height="32" fill="\(right)"/>
    </svg>
    """
    let vector = Choice(kind: "svg", value: svg).image!
    let bitmap = NSBitmapImageRep(data: vector.tiffRepresentation!)!
    let png = bitmap.representation(using: .png, properties: [:])!
    let raster = Choice(kind: "png", value: png.base64EncodedString()).image
    let a = ImageContrast.measure(vector)
    let b = ImageContrast.measure(raster)
    precondition(a.darkText == b.darkText && a.shade == b.shade)
    print(left, right, "SVG and PNG both use dark text =", a.darkText, "shade =", a.shade)
    return a
}
let dark = treatment("#07111F", "#073B4C")
let bright = treatment("#efc87c", "#faeea5")
let mixed = treatment("#07111F", "#aaaaaa")
precondition(!dark.darkText && dark.shade == 0)
precondition(bright.darkText && bright.shade == 0)
precondition(!mixed.darkText && mixed.shade > 0 && mixed.shade < 54)
print("Passed adaptive image contrast, shading percentages", dark.shade, bright.shade, mixed.shade)
let initial = Request(name: "Release notes", icon: nil, background: nil)
var answer = [String: Choice]()
let editor = Editor(initial) { answer = $0 }
precondition(!editor.resetAll.isEnabled && editor.reset.isHidden)
let panel = editor.panel
panel.setFrameOrigin(NSPoint(x: -8000, y: -8000))
panel.makeKeyAndOrderFront(nil)
let file = URL(fileURLWithPath: CommandLine.arguments[1]).absoluteURL.standardizedFileURL
let board = NSPasteboard.withUniqueName()
precondition(board.writeObjects([file as NSURL]))
let drag = Drag(board)
func dropImage() {
    precondition(editor.drop.draggingEntered(drag) == .copy)
    precondition(editor.drop.performDragOperation(drag))
    editor.commit()
}
dropImage()
precondition(answer["icon"]?.kind == "png" && answer["background"] == nil)
let icon = answer["icon"]!
let fox = editor.icons.subviews.compactMap { $0 as? NSButton }.first { $0.title == "🦊" }!
fox.performClick(nil)
editor.mode.selectedSegment = 1
editor.refresh()
dropImage()
board.releaseGlobally()
precondition(answer["background"]?.kind == "png" && answer["icon"]?.value == "🦊")
for (choice, limit) in [(icon, 128), (answer["background"]!, 768)] {
    let data = Data(base64Encoded: choice.value!)!
    let bitmap = NSBitmapImageRep(data: data)!
    precondition(max(bitmap.pixelsWide, bitmap.pixelsHigh) <= limit && data.count <= 512 * 1024)
}
let saved = Request(name: "Test", icon: icon, background: answer["background"])
let reopened = Editor(saved) { answer = $0 }
precondition(!reopened.save.isEnabled && reopened.preview.icon == icon)
reopened.mode.selectedSegment = 1
reopened.refresh()
reopened.reset.performClick(nil)
reopened.commit()
precondition(answer == ["background": .standard])
precondition(reopened.reset.isHidden && reopened.resetAll.isEnabled)
for segment in [0, 1] {
    let both = Editor(saved) { answer = $0 }
    both.mode.selectedSegment = segment
    both.refresh()
    both.resetAll.performClick(nil)
    precondition(both.preview.icon == .standard && both.preview.background == .standard)
    precondition(!both.resetAll.isEnabled && both.save.isEnabled)
    both.dismiss()
    precondition(answer.isEmpty)
    both.save.performClick(nil)
    precondition(answer == ["icon": .standard, "background": .standard])
}
editor.pattern.selectedSegment = 1
editor.hex.stringValue = "493775"
editor.useHex()
editor.commit()
precondition(answer["background"] == Choice(kind: "stripes", value: "#493775"))
precondition(answer["icon"]?.value == "🦊")
editor.dismiss()
precondition(answer.isEmpty)
print("Passed image drops, emoji, color, pattern, reopen, reset and cancel")
DispatchQueue.main.async {
    editor.drop.performClick(nil)
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.75) {
        guard let sheet = panel.attachedSheet as? NSOpenPanel else { exit(2) }
        precondition(!sheet.canChooseDirectories && !sheet.allowsMultipleSelection)
        print("Click opened image chooser", sheet.allowedContentTypes)
        sheet.cancel(nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { exit(0) }
    }
}
DispatchQueue.main.asyncAfter(deadline: .now() + 6) { exit(3) }
app.run()
