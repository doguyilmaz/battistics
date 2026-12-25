import AppKit
import BattisticsCore

struct MenuBarConfig: Equatable {
    var iconStyle = MenuBarIconStyle.bat
    var showGlyph = true
    var primaryText = MenuBarText.chargePercent
    var secondaryText = MenuBarText.none
    var percentInside = false
    var colorLow = true
    var lowThreshold = 20
    var colorHigh = false
    var colorCharging = false
    var temperatureUnit = TemperatureUnit.both
    /// Draws a small trailing cup while a Keep Awake session runs, so the
    /// state is visible without opening the popover. User-toggleable.
    var keepAwakeIcon = false
}

/// MenuBarExtra labels ignore SwiftUI foreground styles (the system renders
/// them as templates), so the whole label is one composite NSImage: glyph
/// plus attributed text. Template when monochrome, tinted image when a
/// color rule applies. Images are cached per state.
@MainActor
enum MenuBarIconRenderer {
    private static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        // Configurable readings such as watts and time can otherwise retain
        // a new image for every value seen during a long-running session.
        cache.countLimit = 256
        return cache
    }()
    private static let height: CGFloat = 18
    private static let glyphSize = NSSize(width: 27, height: 17)
    private static let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)

    static func image(snapshot: BatterySnapshot?, config: MenuBarConfig) -> NSImage {
        let image = draw(snapshot: snapshot, config: config)
        // VoiceOver reads the status item from its image; MenuBarExtra drops
        // a SwiftUI accessibility label.
        let battery = snapshot.flatMap { $0.batteryInstalled ? $0 : nil }
        image.accessibilityDescription = [
            "Battistics",
            battery.map { Formatting.percent(Double($0.percent)) },
            battery?.isCharging == true ? String(localized: "Charging") : nil,
            config.keepAwakeIcon ? String(localized: "Keep Awake") : nil,
        ].compactMap(\.self).joined(separator: ", ")
        return image
    }

    private static func draw(snapshot: BatterySnapshot?, config: MenuBarConfig) -> NSImage {
        // No battery (desktop Macs, read failure): neutral empty template
        // glyph, never a red zero.
        guard let snapshot, snapshot.batteryInstalled else {
            return cachedRender(
                key: "no-battery|\(config.iconStyle.rawValue)|\(config.keepAwakeIcon)",
                percent: nil, charging: false, texts: [], showGlyph: true, tint: nil,
                shape: config.iconStyle, keepAwakeIcon: config.keepAwakeIcon)
        }
        let percent = snapshot.percent
        let charging = snapshot.isCharging
        let external = snapshot.externalConnected
        let inside = config.percentInside && config.showGlyph
        let texts = [config.primaryText, config.secondaryText]
            .filter { !inside || $0 != .chargePercent }
            .compactMap { text(for: $0, snapshot: snapshot, unit: config.temperatureUnit) }
        let tint = tintColor(percent: percent, charging: charging, external: external, config: config)

        let key = "\(percent)|\(charging)|\(external)|\(config.showGlyph)|\(config.iconStyle.rawValue)|\(texts.joined(separator: "·"))|\(tint?.description ?? "template")|\(config.keepAwakeIcon)|\(inside)"
        return cachedRender(
            key: key, percent: percent, charging: charging, texts: texts,
            showGlyph: config.showGlyph, tint: tint, shape: config.iconStyle,
            keepAwakeIcon: config.keepAwakeIcon, percentInside: inside)
    }

    private static func cachedRender(
        key: String, percent: Int?, charging: Bool, texts: [String], showGlyph: Bool,
        tint: NSColor?, shape: MenuBarIconStyle, keepAwakeIcon: Bool, percentInside: Bool = false
    ) -> NSImage {
        if let cached = cache.object(forKey: key as NSString) { return cached }
        let image = render(
            percent: percent, charging: charging, texts: texts,
            showGlyph: showGlyph, tint: tint, shape: shape, keepAwakeIcon: keepAwakeIcon, percentInside: percentInside)
        cache.setObject(image, forKey: key as NSString)
        return image
    }

    /// Status ladder: charging blue, critical red, low orange, full green,
    /// monochrome template otherwise. Each rung is user-toggleable.
    /// Internal so the appearance settings can render true previews.
    static func tintColor(
        percent: Int, charging: Bool, external: Bool, config: MenuBarConfig
    ) -> NSColor? {
        if config.colorCharging, charging { return .systemBlue }
        if config.colorLow, !external {
            if percent <= 10 { return .systemRed }
            if percent <= config.lowThreshold { return .systemOrange }
        }
        if config.colorHigh, percent >= 95 { return .systemGreen }
        return nil
    }

    /// Uses the same dimensions and charging layout as the real status item.
    static func previewImage(percent: Int, charging: Bool, config: MenuBarConfig) -> NSImage {
        let tint = tintColor(percent: percent, charging: charging, external: charging, config: config)
        return render(
            percent: percent, charging: charging, texts: [], showGlyph: true,
            tint: tint, shape: config.iconStyle, keepAwakeIcon: false,
            percentInside: config.percentInside && config.showGlyph)
    }

    private static func text(for kind: MenuBarText, snapshot: BatterySnapshot?, unit: TemperatureUnit) -> String? {
        guard let snapshot else { return nil }
        switch kind {
        case .none:
            return nil
        case .chargePercent:
            return Formatting.percent(Double(snapshot.percent))
        case .healthPercent:
            guard snapshot.hasHealthReading else { return "H—" }
            return "H" + Formatting.percent(snapshot.displayHealthPercent)
        case .timeRemaining:
            guard let minutes = snapshot.timeRemainingMin else { return nil }
            return Formatting.clock(minutes: minutes)
        case .temperature:
            guard let celsius = snapshot.temperatureC else { return nil }
            let value = unit == .fahrenheit ? celsius * 9 / 5 + 32 : celsius
            return "\(Int(value.rounded()))°"
        case .watts:
            guard let watts = snapshot.watts else { return nil }
            return abs(watts).formatted(.number.precision(.fractionLength(1))) + "W"
        case .currentmAh:
            return "\(snapshot.rawCurrentCapacity)"
        }
    }

    // A cup rather than a dot: at this size a 5pt circle reads as an
    // artifact, and it cannot say what it means. The symbol is legible and
    // self-explanatory, and drawing a real glyph avoids the sub-pixel edge
    // trouble a tiny filled circle had.
    private static let awakeSymbolSize = NSSize(width: 12, height: 12)
    private static let awakeGap: CGFloat = 4
    private static let awakeTrailingPad: CGFloat = 1.5

    private static let awakeSymbol: NSImage? = {
        let image = NSImage(
            systemSymbolName: "cup.and.saucer.fill", accessibilityDescription: "Keep Awake")
        return image?.withSymbolConfiguration(
            NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold))
    }()

    private static func render(
        percent: Int?, charging: Bool, texts: [String], showGlyph: Bool, tint: NSColor?,
        shape: MenuBarIconStyle, keepAwakeIcon: Bool, percentInside: Bool
    ) -> NSImage {
        // A small proportional enlargement keeps the original 27:17 silhouette.
        let glyphSize = percentInside ? NSSize(width: 27 * 18 / 17, height: 18) : Self.glyphSize
        let chargingWidth: CGFloat = percentInside && charging ? 12 : 0
        let color = tint ?? .black
        let string = texts.joined(separator: " ")
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let textSize = string.isEmpty ? .zero : (string as NSString).size(withAttributes: attributes)

        var width: CGFloat = 0
        if showGlyph { width += glyphSize.width }
        if showGlyph && !string.isEmpty { width += 4 }
        width += ceil(textSize.width)
        if width == 0 { width = glyphSize.width }
        if keepAwakeIcon { width += awakeGap + awakeSymbolSize.width + awakeTrailingPad }

        width += chargingWidth
        let size = NSSize(width: width, height: height)
        let image = NSImage(size: size, flipped: false) { _ in
            var x: CGFloat = 0
            if showGlyph || string.isEmpty {
                let glyphRect = NSRect(
                    x: 0, y: (height - glyphSize.height) / 2,
                    width: glyphSize.width, height: glyphSize.height)
                BatGlyph.draw(
                    in: glyphRect,
                    style: BatGlyph.Style(
                        color: color, charging: charging,
                        fillFraction: percent.map { CGFloat($0) / 100 },
                        shape: shape, percentage: percentInside ? percent : nil))
                x += glyphSize.width
                if chargingWidth > 0, let bolt = NSImage(systemSymbolName: "bolt.fill", accessibilityDescription: "Charging") {
                    let box = NSRect(x: glyphSize.width + 3, y: 3, width: 8, height: 12)
                    bolt.draw(in: box)
                    color.setFill()
                    box.fill(using: .sourceAtop)
                    x += chargingWidth
                }
            }
            if !string.isEmpty {
                if showGlyph { x += 4 }
                (string as NSString).draw(
                    at: NSPoint(x: x, y: (height - textSize.height) / 2 + 0.5),
                    withAttributes: attributes)
                x += ceil(textSize.width)
            }
            if keepAwakeIcon, let symbol = awakeSymbol {
                let box = NSRect(
                    x: x + awakeGap, y: (height - awakeSymbolSize.height) / 2,
                    width: awakeSymbolSize.width, height: awakeSymbolSize.height)
                symbol.draw(
                    in: box, from: .zero, operation: .sourceOver, fraction: 1,
                    respectFlipped: true, hints: nil)
                // Symbols carry their own color; sourceAtop repaints only the
                // pixels the glyph actually covers, leaving everything else
                // in the composite untouched.
                color.setFill()
                box.fill(using: .sourceAtop)
            }
            return true
        }
        image.isTemplate = tint == nil
        return image
    }
}
