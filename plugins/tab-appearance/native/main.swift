import AppKit

let input = FileHandle.standardInput.readDataToEndOfFile()
if CommandLine.arguments.dropFirst().first == "--contrast" {
    let images = try JSONDecoder().decode([Choice].self, from: input)
    let results = images.map { ImageContrast.measure($0.image) }
    FileHandle.standardOutput.write(try JSONEncoder().encode(results))
    exit(0)
}
let request = try JSONDecoder().decode(Request.self, from: input)
if CommandLine.arguments.dropFirst().first == "--preview" {
    guard let png = Preview.examples(request) else { exit(1) }
    FileHandle.standardOutput.write(png)
    exit(0)
}
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let editor = Editor(request) { changes in
    if !changes.isEmpty, let data = try? JSONEncoder().encode(changes) {
        FileHandle.standardOutput.write(data)
    }
    DispatchQueue.main.async { NSApp.terminate(nil) }
}
editor.panel.center()
editor.panel.makeKeyAndOrderFront(nil)
app.activate(ignoringOtherApps: true)
app.run()
