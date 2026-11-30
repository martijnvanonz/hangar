import Foundation
import CryptoKit

/// URLSession download with progress, moved to a fixed destination.
final class Downloader: NSObject, URLSessionDownloadDelegate {
    private var cont: CheckedContinuation<Void, Error>?
    private let dest: URL
    private let progress: (Double) -> Void
    private var lastReport = Date.distantPast

    private init(dest: URL, progress: @escaping (Double) -> Void) {
        self.dest = dest
        self.progress = progress
    }

    static func fetch(_ url: URL, to dest: URL, progress: @escaping (Double) -> Void = { _ in }) async throws {
        let d = Downloader(dest: dest, progress: progress)
        let session = URLSession(configuration: .default, delegate: d, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            d.cont = c
            session.downloadTask(with: url).resume()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0, Date().timeIntervalSince(lastReport) > 0.15 else { return }
        lastReport = Date()
        progress(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            cont?.resume(throwing: HangarError("Download failed (HTTP \(http.statusCode)): \(downloadTask.originalRequest?.url?.lastPathComponent ?? "")"))
            cont = nil
            return
        }
        do {
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: location, to: dest)
            progress(1)
            cont?.resume()
        } catch {
            cont?.resume(throwing: error)
        }
        cont = nil
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            cont?.resume(throwing: error)
            cont = nil
        }
    }

    static func sha256(_ path: String) -> String? {
        guard let h = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? h.close() }
        var hasher = SHA256()
        while let chunk = try? h.read(upToCount: 4 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// digest is GitHub's "sha256:<hex>" value. No digest: nothing to check.
    static func verify(_ path: String, digest: String?) throws {
        guard let digest, digest.hasPrefix("sha256:") else { return }
        let want = String(digest.dropFirst(7)).lowercased()
        guard sha256(path) == want else {
            try? FileManager.default.removeItem(atPath: path)
            throw HangarError("Checksum mismatch for \((path as NSString).lastPathComponent). The download was deleted.")
        }
    }

    /// Downloads a GitHub release asset into ~/.hangar/downloads, reusing a verified copy.
    static func asset(_ a: GitHubAPI.Release.Asset, progress: @escaping (Double) -> Void) async throws -> String {
        let path = Paths.downloads + "/" + a.name
        if Paths.exists(path), let d = a.digest, d == "sha256:" + (sha256(path) ?? "") { progress(1); return path }
        try await fetch(URL(string: a.browser_download_url)!, to: URL(fileURLWithPath: path), progress: progress)
        try verify(path, digest: a.digest)
        return path
    }
}
