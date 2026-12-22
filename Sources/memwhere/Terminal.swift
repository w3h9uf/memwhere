import Darwin
import Foundation

struct Terminal {
    enum Color: String {
        case magenta = "35", cyan = "36", yellow = "33", blue = "34", green = "32", red = "31", gray = "90"
        case bold = "1"
    }

    var useColor: Bool
    var width: Int

    static func current() -> Terminal {
        var size = winsize()
        let known = ioctl(STDOUT_FILENO, TIOCGWINSZ, &size) == 0 && size.ws_col > 0
        let environment = ProcessInfo.processInfo.environment
        let color = isatty(STDOUT_FILENO) == 1 && environment["NO_COLOR"] == nil && environment["TERM"] != "dumb"
        return Terminal(useColor: color, width: min(max(known ? Int(size.ws_col) : 100, 60), 120))
    }

    func paint(_ text: String, _ color: Color) -> String {
        useColor ? "\u{1B}[\(color.rawValue)m\(text)\u{1B}[0m" : text
    }
}

/// Process and file names are not ours: strip control characters so they can't drive the terminal.
func printable(_ text: String) -> String {
    String(String.UnicodeScalarView(text.unicodeScalars.filter { $0.properties.generalCategory != .control }))
}

func size(_ bytes: UInt64) -> String {
    let gigabytes = Double(bytes) / Double(1 << 30)
    if gigabytes >= 99.95 { return String(format: "%.0f GB", gigabytes) }
    if gigabytes >= 0.995 { return String(format: "%.1f GB", gigabytes) }
    return String(format: "%.0f MB", Double(bytes) / Double(1 << 20))
}

func padded(_ text: String, _ width: Int) -> String {
    text.count >= width ? text : text + String(repeating: " ", count: width - text.count)
}

func rightAligned(_ text: String, _ width: Int) -> String {
    text.count >= width ? text : String(repeating: " ", count: width - text.count) + text
}

func truncated(_ text: String, _ width: Int) -> String {
    text.count <= width ? text : text.prefix(max(0, width - 1)) + "…"
}
