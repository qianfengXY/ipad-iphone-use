import AppKit

func menuBarImage(bundle: Bundle = .main) -> NSImage? {
    guard let url = bundle.url(forResource:"MenuBarTemplate",withExtension:"png"),
          let image = NSImage(contentsOf:url) else { return nil }
    if let retina = bundle.url(forResource:"MenuBarTemplate@2x",withExtension:"png"),
       let data = try? Data(contentsOf:retina), let rep = NSBitmapImageRep(data:data) {
        rep.size = image.size
        image.addRepresentation(rep)
    }
    image.isTemplate = true
    image.accessibilityDescription = L("iPad 与 iPhone 设备","iPad and iPhone devices")
    return image
}
