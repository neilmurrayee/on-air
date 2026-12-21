import AppKit
import ApplicationServices

/// Reads whether you are muted in Zoom, for the opt-in "Only when unmuted in Zoom".
///
/// Zoom keeps its microphone stream running while you are muted, so the audio
/// signals cannot tell muted from live. Its menu bar can: during a meeting it
/// offers "Mute audio" while you are live and "Unmute audio" while you are muted.
/// Reading another app's menu needs the Accessibility permission. The titles come
/// from Zoom's own translation files, so every language Zoom ships is covered.
///
/// Not thread-safe: `MediaMonitor` uses it only on its own queue.
final class ZoomMuteReader {
    static let bundleID = "us.zoom.xos"

    struct Titles { var mute: Set<String>; var unmute: Set<String> }

    private var titlesPID: pid_t = 0
    private var titles = Titles(mute: [], unmute: [])
    private var item: AXUIElement?      // the mute item found last, re-read until it goes away
    private var nextSearch = DispatchTime(uptimeNanoseconds: 0)

    private struct Stalled: Error {}

    /// true: muted. false: live. nil: can't tell (no permission, not in a meeting,
    /// a title we don't know, Zoom not answering), which the caller treats as live.
    ///
    /// Called four times a second during a Zoom call, so the usual path is a single
    /// request: the title of the item found last. Searching the whole menu bar costs
    /// a hundred or so, so after a search finds nothing the next waits three seconds.
    func read(pid: pid_t) -> Bool? {
        if pid != titlesPID {       // a new Zoom, perhaps updated: its titles may have changed
            guard let url = NSRunningApplication(processIdentifier: pid)?.bundleURL else { return nil }
            titles = Self.loadTitles(appURL: url)
            titlesPID = pid
            item = nil
            nextSearch = .now()
        }
        do {
            // Without the permission this read fails too, and we fall through.
            if let item, let muted = try state(of: item) { return muted }
            item = nil
            guard DispatchTime.now() >= nextSearch, AXIsProcessTrusted() else { return nil }
            // Every request is a round trip to Zoom's main thread. A busy Zoom must
            // not hold up camera and mic polling for the default six seconds.
            AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.25)
            guard let (found, muted) = try findMuteItem(pid: pid) else {
                nextSearch = .now() + 3
                return nil
            }
            item = found
            return muted
        } catch {
            return nil              // Zoom is busy; try again next time
        }
    }

    /// An ambiguous title counts as live: a false alarm beats a missed one.
    static func muted(title: String, _ titles: Titles) -> Bool? {
        let title = title.lowercased()
        if titles.mute.contains(title) { return false }
        if titles.unmute.contains(title) { return true }
        return nil
    }

    /// The menu titles in every language Zoom ships, from its Localizable.strings.
    /// shortcut: relies on Zoom keying these strings by their English text; if it
    /// renames the keys nothing matches and the banner shows as it would without
    /// this mode, so check the keys if the mode stops working after a Zoom update.
    static func loadTitles(appURL: URL) -> Titles {
        var titles = Titles(mute: [], unmute: [])
        let resources = appURL.appendingPathComponent("Contents/Resources")
        let dirs = (try? FileManager.default.contentsOfDirectory(at: resources, includingPropertiesForKeys: nil)) ?? []
        for dir in dirs where dir.pathExtension == "lproj" {
            guard let strings = NSDictionary(contentsOf: dir.appendingPathComponent("Localizable.strings"))
                as? [String: Any] else { continue }
            for key in ["Mute Audio", "Mute My Audio"] {
                if let title = strings[key] as? String { titles.mute.insert(title.lowercased()) }
            }
            for key in ["Unmute Audio", "Unmute My Audio"] {
                if let title = strings[key] as? String { titles.unmute.insert(title.lowercased()) }
            }
        }
        return titles
    }

    private func state(of item: AXUIElement) throws -> Bool? {
        (try Self.value(item, kAXTitleAttribute) as? String).flatMap { Self.muted(title: $0, titles) }
    }

    /// Menu bar, then each menu, then its items, looking for a title we know.
    private func findMuteItem(pid: pid_t) throws -> (AXUIElement, Bool)? {
        let app = AXUIElementCreateApplication(pid)
        guard let bar = try Self.value(app, kAXMenuBarAttribute) else { return nil }
        for menu in try Self.children(bar as! AXUIElement) {
            for list in try Self.children(menu) {
                for item in try Self.children(list) {
                    if let muted = try state(of: item) { return (item, muted) }
                }
            }
        }
        return nil
    }

    private static func children(_ element: AXUIElement) throws -> [AXUIElement] {
        try value(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
    }

    private static func value(_ element: AXUIElement, _ attribute: String) throws -> CFTypeRef? {
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        // Timed out: give up on this read rather than wait out every remaining item.
        if error == .cannotComplete { throw Stalled() }
        return error == .success ? value : nil
    }
}
