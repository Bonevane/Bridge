import SwiftUI

/// Everything moving between this Mac and the phone, seen as one batch: which
/// file it's on, how many there are, and how far the whole lot has come.
/// Whatever starts a transfer (the Files window, a drop on the phone window,
/// files shared from the phone) reports here, so every place that shows
/// progress shows the same.
///
/// Files are copied one after another on a background queue; the numbers are
/// kept under a lock and handed to the main thread a few times a second.
final class Transfers: ObservableObject {
    static let shared = Transfers()

    struct Now: Equatable {
        var verb = ""                    // "Downloading"
        var name = ""                    // the file being copied
        var index = 1, count = 1         // it's number 3 of 12
        var fileDone: UInt64 = 0, fileTotal: UInt64 = 0
        var done: UInt64 = 0, total: UInt64 = 0
        var perSecond: Double = 0

        var several: Bool { count > 1 }
        var title: String { several ? "\(verb) \(index) of \(count)" : "\(verb) \(name)" }
        var fraction: Double { total > 0 ? min(1, Double(done) / Double(total)) : 0 }
        var fileFraction: Double { fileTotal > 0 ? min(1, Double(fileDone) / Double(fileTotal)) : 1 }
        var amount: String { "\(PhoneFiles.humanSize(done)) of \(PhoneFiles.humanSize(total))" }
        /// "2 min left", once there's a speed to go by.
        var timeLeft: String? {
            guard perSecond > 1000, total > done else { return nil }
            let s = Double(total - done) / perSecond
            if s < 10 { return "a few seconds left" }
            if s < 60 { return "\(Int(s / 10) * 10) s left" }
            if s < 3600 { return "\(Int((s / 60).rounded(.up))) min left" }
            return String(format: "%.1f h left", s / 3600)
        }
        var detail: String { [amount, timeLeft].compactMap { $0 }.joined(separator: " · ") }
    }

    /// Nil when nothing is moving.
    @Published private(set) var now: Now?

    /// One thing you asked for: "download these four". Its files count towards the batch.
    final class Job {
        fileprivate let verb: String
        fileprivate var count: Int, bytes: UInt64            // in all
        fileprivate var finished = 0, finishedBytes: UInt64 = 0
        fileprivate var name = "", fileDone: UInt64 = 0, fileTotal: UInt64 = 0

        fileprivate init(verb: String, count: Int, bytes: UInt64) { self.verb = verb; self.count = count; self.bytes = bytes }

        /// What there is to do, once that's known (the insides of a folder, say).
        func plan(count: Int, bytes: UInt64) { Transfers.shared.change { self.count = count; self.bytes = bytes } }
        func start(_ name: String, size: UInt64) {
            Transfers.shared.change { self.name = name; self.fileDone = 0; self.fileTotal = size; Transfers.shared.mark = nil }
        }
        func progress(_ done: UInt64, _ total: UInt64) {
            Transfers.shared.change { Transfers.shared.measure(from: self.fileDone, to: done); self.fileDone = done; self.fileTotal = total }
        }
        /// This one is over: copied, already here, or left out.
        func finish(size: UInt64) {
            Transfers.shared.change { self.finished += 1; self.finishedBytes += size; self.fileDone = 0; self.fileTotal = 0 }
        }
    }

    private let lock = NSLock()
    private var jobs: [Job] = []             // the first is the one running
    private var ended: [Job] = []            // over, but still part of what you see
    private var speed: Double = 0
    fileprivate var mark: Date?
    private var published = Date.distantPast
    private var publishing = false

    func add(_ verb: String, count: Int = 1, bytes: UInt64 = 0) -> Job {
        let job = Job(verb: verb, count: count, bytes: bytes)
        change { self.jobs.append(job) }
        return job
    }

    func remove(_ job: Job) {
        change {
            self.jobs.removeAll { $0 === job }
            // Cancelled half way: count only what it got through.
            job.count = job.finished; job.bytes = job.finishedBytes
            self.ended.append(job)
            if self.jobs.isEmpty { self.ended = []; self.speed = 0; self.mark = nil }
        }
    }

    /// True while anything is waiting or moving.
    var busy: Bool { lock.lock(); defer { lock.unlock() }; return !jobs.isEmpty }

    fileprivate func change(_ body: () -> Void) {
        lock.lock()
        body()
        // At most ten times a second: a folder of small files changes far faster.
        let wait = max(0, 0.1 - Date().timeIntervalSince(published))
        let schedule = !publishing
        publishing = true
        lock.unlock()
        guard schedule else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) {
            self.lock.lock()
            self.publishing = false
            self.published = Date()
            let new = self.snapshot()
            self.lock.unlock()
            if new != self.now { self.now = new }
        }
    }

    /// A speed that follows the last few seconds. Called under the lock.
    fileprivate func measure(from old: UInt64, to new: UInt64) {
        let at = Date()
        defer { mark = at }
        // The first report of a file may include what an earlier try had already copied.
        guard let last = mark, new >= old else { return }
        let seconds = at.timeIntervalSince(last)
        guard seconds > 0.02 else { return }
        let current = Double(new - old) / seconds
        let weight = min(1, seconds / 4)
        speed = speed == 0 ? current : speed * (1 - weight) + current * weight
    }

    private func snapshot() -> Now? {
        guard let running = jobs.first else { return nil }
        let all = ended + jobs
        let finished = all.reduce(0) { $0 + $1.finished }
        let count = all.reduce(0) { $0 + $1.count }
        let finishedBytes = all.reduce(UInt64(0)) { $0 + $1.finishedBytes }
        let total = all.reduce(UInt64(0)) { $0 + $1.bytes }
        guard !running.name.isEmpty else { return nil }      // still looking what there is
        return Now(verb: running.verb, name: running.name, index: min(finished + 1, max(count, 1)), count: count,
                   fileDone: running.fileDone, fileTotal: running.fileTotal,
                   done: finishedBytes + running.fileDone, total: max(total, finishedBytes + running.fileTotal), perSecond: speed)
    }
}

/// How a transfer is going. One file: one bar. Several: "3 of 12" over a bar
/// for all of them, and the file it's on under it with a bar of its own.
struct TransferView: View {
    let now: Transfers.Now
    var narrow = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(now.title).font(.system(size: 12, weight: .medium)).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 6)
                if !narrow { amount }
                Button { PhoneFiles.cancelAll() } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                    .buttonStyle(.plain)
                    .help("Cancel")
            }
            ProgressView(value: now.fraction).controlSize(.small)
            if narrow { amount }
            if now.several {
                HStack(spacing: 8) {
                    Text(now.name).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 6)
                    ProgressView(value: now.fileFraction).controlSize(.mini).frame(width: narrow ? 60 : 120)
                    Text("\(Int(now.fileFraction * 100))%").monospacedDigit().frame(width: 34, alignment: .trailing)
                }
                .font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var amount: some View {
        Text(now.detail).font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
    }
}
