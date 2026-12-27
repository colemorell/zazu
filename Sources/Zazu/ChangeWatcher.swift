import Foundation

final class ChangeWatcher {
    private let paths: [String]
    private let queue = DispatchQueue(label: "zazu.watch")
    private let changed = DispatchSemaphore(value: 0)
    private var sources: [DispatchSourceFileSystemObject] = []

    init(directory: String, files: [String]) {
        paths = [directory] + files.map { (directory as NSString).appendingPathComponent($0) }
        queue.sync { arm() }
    }

    func wait(timeout: TimeInterval) -> Bool {
        let woke = changed.wait(timeout: .now() + timeout) == .success
        while changed.wait(timeout: .now()) == .success {}
        return woke
    }

    private func arm() {
        sources.forEach { $0.cancel() }
        sources = paths.compactMap { path in
            let fd = Darwin.open(path, O_EVTONLY)
            guard fd >= 0 else { return nil }
            let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .extend, .delete, .rename], queue: queue)
            src.setEventHandler { [weak self] in
                guard let self else { return }
                if !src.data.isDisjoint(with: [.delete, .rename]) { self.arm() }
                self.changed.signal()
            }
            src.setCancelHandler { close(fd) }
            src.resume()
            return src
        }
    }

    func poke() { changed.signal() }

    func refresh() { queue.async { self.arm() } }
}
