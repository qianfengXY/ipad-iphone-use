import AppKit

// Only the disabled rows above the first separator belong to this section.
// A newly active device adds a connection summary even if the device count is unchanged.
@MainActor struct DeviceStatusRows {
    private var items: [NSMenuItem] = []

    mutating func update(_ titles: [String], in menu: NSMenu) {
        while items.count > titles.count {
            menu.removeItem(items.removeLast())
        }
        for (index, title) in titles.enumerated() {
            if index == items.count {
                let item = menu.insertItem(withTitle:title, action:nil, keyEquivalent:"", at:index)
                item.isEnabled = false
                items.append(item)
            } else if items[index].title != title {
                items[index].title = title
            }
        }
    }
}
