import Foundation

// One session per engine. Completion runs after extraction and model-specific checks.
final class SpeechDownload:NSObject,URLSessionDownloadDelegate {
    let source,root,unused:URL
    let ready:()->Bool
    init(source:URL,root:URL,unused:URL,ready:@escaping()->Bool){
        self.source=source
        self.root=root
        self.unused=unused
        self.ready=ready
    }
    private(set) var downloading = false
    private var onProgress: ((Double) -> Void)?
    private var onDownloaded: ((Bool) -> Void)?
    private var session: URLSession?

    func download(progress: @escaping (Double) -> Void, done: @escaping (Bool) -> Void) {
        guard !downloading else { return }
        downloading = true
        onProgress = progress
        onDownloaded = done
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let s = URLSession(configuration: .default, delegate: self, delegateQueue: .main)
        session = s
        s.downloadTask(with: source).resume()
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        onProgress?(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // The temporary file goes away when this returns: move it first.
        let archive = root.appendingPathComponent("model.tar.bz2")
        try? FileManager.default.removeItem(at: archive)
        let code = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200, (try? FileManager.default.moveItem(at: location, to: archive)) != nil else {
            finishDownload(false)
            return
        }
        DispatchQueue.global(qos: .utility).async {
            let tar = Process()
            tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
            tar.arguments = ["-xjf", archive.path, "-C", self.root.path]
            do {
                try tar.run()
                tar.waitUntilExit()
            } catch {}
            try? FileManager.default.removeItem(at: archive)
            try? FileManager.default.removeItem(at: self.unused)
            DispatchQueue.main.async { self.finishDownload(self.ready()) }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if error != nil { finishDownload(false) }
    }

    private func finishDownload(_ ok: Bool) {
        guard downloading else { return }
        downloading = false
        session?.finishTasksAndInvalidate()
        session = nil
        let done = onDownloaded
        onDownloaded = nil
        onProgress = nil
        done?(ok)
    }
}
