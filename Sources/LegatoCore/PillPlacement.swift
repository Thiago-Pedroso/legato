import CoreGraphics

/// Picks the display the pill goes on. With more than one display the pointer is often parked on
/// another screen than the text being dictated into, so the focused window decides, and the
/// pointer only breaks a tie or stands in when no window is known.
public enum PillPlacement {
    /// `window` and `screens` are in Cocoa coordinates (origin at the bottom left of the primary
    /// display). Returns an index into `screens`, or nil when there are none.
    public static func screen(for window: CGRect?, mouse: CGPoint, screens: [CGRect]) -> Int? {
        guard !screens.isEmpty else { return nil }
        if let window, !window.isEmpty {
            let overlaps = screens.map { area($0.intersection(window)) }
            if let best = overlaps.max(), best > 0 { return overlaps.firstIndex(of: best) }
        }
        return screens.firstIndex { $0.contains(mouse) } ?? 0
    }

    /// Accessibility reports frames from the top left of the primary display, y growing down;
    /// Cocoa counts from its bottom left, y growing up.
    public static func cocoaRect(fromAccessibility rect: CGRect, primaryHeight: CGFloat) -> CGRect {
        CGRect(x: rect.minX, y: primaryHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    private static func area(_ rect: CGRect) -> CGFloat {
        rect.isNull ? 0 : rect.width * rect.height
    }
}
