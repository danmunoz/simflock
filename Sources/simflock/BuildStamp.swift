import MachO
import SimflockCore

/// The build stamp linked into this binary, if any (`SimflockVersion.stampSection`).
enum BuildStamp {
    /// The section's text, or nil when the binary was built without one (a plain `swift build`).
    static var embedded: String? {
        let header = #dsohandle.assumingMemoryBound(to: mach_header_64.self)
        var size: UInt = 0
        guard let bytes = getsectiondata(header, SimflockVersion.stampSegment, SimflockVersion.stampSection, &size),
              size > 0
        else { return nil }
        return String(decoding: UnsafeBufferPointer(start: bytes, count: Int(size)), as: UTF8.self)
    }
}
