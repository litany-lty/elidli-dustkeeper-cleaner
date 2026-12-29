import Foundation

/// A ticket names one credential generation. Rotation never lets a pending
/// request read the replacement key. Neither key nor ticket is persisted.
final class BrainSession {
    static let live = BrainSession()
    enum Storage { case memory, encryptedFile }
    private let lock = NSLock()
    private var data = Data()
    private var owner: (ticket: UUID, storage: Storage)?
    var storage: Storage? { lock.withLock { owner?.storage } }
    var ticket: UUID? { lock.withLock { owner?.ticket } }
    deinit { reset() }
    private func reset() {
        data.resetBytes(in:data.indices)
        data = Data()
        owner = nil
    }
    func clear() { lock.withLock { reset() } }
    @discardableResult func accept(_ key:String, as storage:Storage) -> Bool {
        guard storage == .encryptedFile ? BrainConfig.validToken(key) : BrainConfig.acceptsInput(key) else { return false }
        lock.withLock {
            reset()
            data = Data(key.utf8)
            owner = (UUID(),storage)
        }
        return true
    }
    // Call only after the owner has rechecked its approved scope.
    func restore(_ answer: BrainConfig.OneRead?) -> String? {
        switch answer {
        case .value(let key): return accept(key,as:.encryptedFile) ? nil : "已存密钥无法使用，未修改加密文件。"
        case .cancelled: return "你已取消本次授权，没有发送请求。"
        case .busy: return "加密文件正在使用，未重试。"
        case .missing: return "没有找到已存密钥，请在大脑设置中检查。"
        case .blocked: return "暂时无法打开加密文件。"
        case .failed: return "无法打开加密文件，已停止。原文件不变。"
        case nil: return "读取加密文件超时，未自动重试。"
        }
    }
    func read(_ ticket:UUID?) -> BrainConfig.SavedKey {
        lock.withLock {
            guard let owner, owner.ticket == ticket, !data.isEmpty else { return .unavailable }
            return .found(String(decoding:data,as:UTF8.self))
        }
    }
}
