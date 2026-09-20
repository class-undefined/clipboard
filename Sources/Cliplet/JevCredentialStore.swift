import Foundation
import CryptoKit
import Darwin

/// 把 Jev 的 API Key 以可逆加密形式存到 `~/.config/Cliplet/credentials.json`。
///
/// 威胁模型要说清楚：派生密钥的材料（硬件 UUID + 用户名）在同一台机器上可读，
/// 所以这挡的是备份、dotfiles 同步、误分享、截屏泄密，**不挡本机有权限的攻击者**。
/// 相对项目原本「数据不上传、也未额外加密」的姿态是一步增强，但不是强密钥保护。
final class JevCredentialStore {
    struct Envelope: Codable, Equatable {
        var version: Int = 1
        var salt: Data
        var sealed: Data
    }

    enum Failure: LocalizedError, Equatable {
        case undecryptable
        case write(String)

        var errorDescription: String? {
            switch self {
            case .undecryptable: return "无法解密已保存的密钥，请重新输入"
            case .write(let detail): return "密钥保存失败：\(detail)"
            }
        }
    }

    private static let info = Data("Cliplet.JevCredential.v1".utf8)

    private let file: URL
    private let machineIdentity: () -> String

    init(file: URL? = nil, machineIdentity: @escaping () -> String = JevCredentialStore.hardwareIdentity) {
        self.file = file ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/Cliplet/credentials.json")
        self.machineIdentity = machineIdentity
    }

    var location: URL { file }

    /// 硬件 UUID 取不到时退化为用户级标识；两者都取不到才返回 nil。
    static func hardwareIdentity() -> String {
        if let uuid = hardwareUUID() { return uuid + "\u{0}" + NSUserName() }
        return NSUserName()
    }

    private static func hardwareUUID() -> String? {
        var uuid = uuid_t(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        var timeout = timespec(tv_sec: 0, tv_nsec: 0)
        guard gethostuuid(&uuid, &timeout) == 0 else { return nil }
        return withUnsafeBytes(of: uuid) { Data($0) }.map { String(format: "%02x", $0) }.joined()
    }

    /// 读取并解密。文件不存在返回 nil；存在但解不开抛 `undecryptable`，
    /// 不能当成「没有密钥」，否则会静默覆盖用户已保存的凭据。
    func load() throws -> String? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        let envelope: Envelope
        do { envelope = try JSONDecoder().decode(Envelope.self, from: data) }
        catch { throw Failure.undecryptable }
        guard envelope.version == 1 else { throw Failure.undecryptable }
        do {
            let box = try AES.GCM.SealedBox(combined: envelope.sealed)
            let key = Self.deriveKey(salt: envelope.salt, identity: machineIdentity())
            let plaintext = try AES.GCM.open(box, using: key)
            guard let value = String(data: plaintext, encoding: .utf8) else { throw Failure.undecryptable }
            return value
        } catch {
            throw Failure.undecryptable
        }
    }

    func save(_ apiKey: String) throws {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try? FileManager.default.setAttributes([.posixPermissions: 0o700],
                                                   ofItemAtPath: file.deletingLastPathComponent().path)
            let salt = Self.randomSalt()
            let key = Self.deriveKey(salt: salt, identity: machineIdentity())
            let sealed = try AES.GCM.seal(Data(apiKey.utf8), using: key).combined ?? Data()
            let envelope = Envelope(salt: salt, sealed: sealed)
            let data = try JSONEncoder().encode(envelope)
            try data.write(to: file, options: [.atomic])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        } catch let failure as Failure {
            throw failure
        } catch {
            throw Failure.write(error.localizedDescription)
        }
    }

    func clear() {
        try? FileManager.default.removeItem(at: file)
    }

    private static func randomSalt() -> Data {
        var bytes = [UInt8](repeating: 0, count: 32)
        for index in bytes.indices { bytes[index] = UInt8.random(in: .min ... .max) }
        return Data(bytes)
    }

    private static func deriveKey(salt: Data, identity: String) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: Data(identity.utf8)),
                               salt: salt, info: info, outputByteCount: 32)
    }
}
