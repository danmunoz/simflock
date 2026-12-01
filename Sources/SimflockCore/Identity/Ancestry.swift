/// The parent chain of a process: the process itself, its parent, and so on up the tree.
public struct Ancestry: Sendable, Hashable {
    public enum End: Sendable, Hashable {
        /// The next PID is 0 or 1 (launchd), which is not read.
        case root
        case gone(pid: Int32)
        case unknown(pid: Int32, errno: Int32)
        /// This PID came up a second time.
        case repeated(pid: Int32)
        case depthLimit
    }

    public static let defaultMaxDepth = 64

    /// The start process first, then each parent.
    public let chain: [ProcessEntry]
    public let end: End

    public init(from pid: Int32, in table: some ProcessTable, maxDepth: Int = Ancestry.defaultMaxDepth) {
        var chain: [ProcessEntry] = []
        var seen: Set<Int32> = []
        var next = pid
        var end: End
        while true {
            // A PID below 0 cannot come from the kernel; end the walk like launchd.
            if next <= 1 { end = .root; break }
            if chain.count >= maxDepth { end = .depthLimit; break }
            if !seen.insert(next).inserted { end = .repeated(pid: next); break }
            switch table.lookup(pid: next) {
            case .alive(let entry):
                chain.append(entry)
                next = entry.parentPID
                continue
            case .gone:
                end = .gone(pid: next)
            case .unknown(let code):
                end = .unknown(pid: next, errno: code)
            }
            break
        }
        self.chain = chain
        self.end = end
    }
}
