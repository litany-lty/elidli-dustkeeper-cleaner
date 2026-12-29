import Foundation
import CryptoKit
import Security
import LocalAuthentication
import Darwin

/// A local encrypted file. No SecItem, synced item, password, embedded master
/// secret or plaintext fallback. The Secure Enclave representation is an opaque
/// hardware-wrapped private key. Someone controlling the unlocked user account
/// is outside the protection provided by automatic local decryption.
struct LocalCredential {
    static let current = LocalCredential(home: URL(fileURLWithPath: NSHomeDirectory()))
    static let file = "deepseek.v1"
    static let folder = "credentials"
    static let location = "~/.dustkeeper-pet/credentials/"
    let home: URL
    private static let domain = Data("com.litany.dustkeeper.pet/deepseek/v1".utf8)
    private static let maxBytes = 16384
    private enum Failure: Error { case missing, unsafe, unavailable }
    private struct Envelope: Codable {
        let version: Int
        let wrapped: Data
        let peer: Data
        let salt: Data
        let box: Data
    }
    private typealias DeviceKey = SecureEnclave.P256.KeyAgreement.PrivateKey
    private func context() throws -> LAContext {
        let ctx = LAContext()
        ctx.interactionNotAllowed = true
        guard SecureEnclave.isAvailable, ctx.interactionNotAllowed else {throw Failure.unavailable}
        return ctx
    }
    private func derive(_ device:DeviceKey, _ peer:Data, _ salt:Data) throws -> SymmetricKey {
        let publicKey = try P256.KeyAgreement.PublicKey(x963Representation:peer)
        let shared = try device.sharedSecretFromKeyAgreement(with:publicKey)
        return shared.hkdfDerivedSymmetricKey(using:SHA256.self,salt:salt,
                                              sharedInfo:Self.domain,outputByteCount:32)
    }
    private func encode(_ value:String) throws -> Data {
        let ctx = try context()
        defer{ctx.invalidate()}
        guard let acl = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                                                       [.privateKeyUsage], nil) else {throw Failure.unavailable}
        let device = try DeviceKey(accessControl:acl,authenticationContext:ctx)
        let peer = P256.KeyAgreement.PrivateKey().publicKey.x963Representation
        let salt = SymmetricKey(size:.bits256).withUnsafeBytes { Data($0) }
        let wrapped = device.dataRepresentation
        var text = Data(value.utf8)
        defer{text.resetBytes(in:0..<text.count)}
        let key = try derive(device,peer,salt)
        guard let box = try AES.GCM.seal(text,using:key,authenticating:Self.domain+wrapped+peer+salt).combined
            else {throw Failure.unavailable}
        return try JSONEncoder().encode(Envelope(version:1,wrapped:wrapped,peer:peer,salt:salt,box:box))
    }
    private func decode(_ bytes:Data) throws -> String {
        let v = try JSONDecoder().decode(Envelope.self,from:bytes)
        guard v.version==1, (1...8192).contains(v.wrapped.count), v.peer.count==65,
              v.salt.count==32, (32...540).contains(v.box.count) else{throw Failure.unsafe}
        let ctx = try context()
        defer{ctx.invalidate()}
        let device = try DeviceKey(dataRepresentation:v.wrapped,authenticationContext:ctx)
        let key = try derive(device,v.peer,v.salt)
        let sealed = try AES.GCM.SealedBox(combined:v.box)
        var clear = try AES.GCM.open(sealed,using:key,authenticating:Self.domain+v.wrapped+v.peer+v.salt)
        defer{clear.resetBytes(in:0..<clear.count)}
        guard let value=String(data:clear,encoding:.utf8),BrainConfig.acceptsInput(value) else{throw Failure.unsafe}
        return value
    }

    // Directory descriptors pin each component. Never chmod the user's home,
    // follow links, overwrite arbitrary destinations or parse an unbounded file.
    private func directory<T>(writing:Bool, create:Bool=false, _ op:(Int32)throws->T) throws -> T {
        let flags = O_DIRECTORY | O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC
        let root = open(home.path,flags)
        guard root >= 0 else{throw Failure.unsafe}
        defer{close(root)}
        var s = stat()
        guard fstat(root,&s)==0, s.st_uid==getuid() else{throw Failure.unsafe}
        func child(_ dir:Int32,_ name:String,privateOnly:Bool) throws -> Int32 {
            if create, mkdirat(dir,name,0o700) != 0, errno != EEXIST {throw Failure.unsafe}
            let fd=openat(dir,name,flags)
            guard fd>=0 else{throw errno==ENOENT ? Failure.missing:Failure.unsafe}
            var entry=stat()
            guard fstat(fd,&entry)==0, entry.st_uid==getuid(), entry.st_dev==s.st_dev,
                  (entry.st_mode & (privateOnly ? 0o777:0o022)) == (privateOnly ? 0o700:0)
                  else{close(fd);throw Failure.unsafe}
            return fd
        }
        let data = try child(root,".dustkeeper-pet",privateOnly:false)
        defer{close(data)}
        let dir = try child(data,Self.folder,privateOnly:true)
        defer{close(dir)}
        guard flock(dir,(writing ? LOCK_EX:LOCK_SH)|LOCK_NB)==0 else{throw Failure.unavailable}
        return try op(dir)
    }
    private func record(_ dir:Int32,read:Bool=true)throws->AgentDocumentStore {
        try AgentDocumentStore(dir,Self.file,limit:Self.maxBytes,read:read,ownerOnly:true)
    }
    var exists:Bool {
        (try? directory(writing:false){try record($0,read:false).identity != nil}) ?? false
    }
    func load()->BrainConfig.SavedKey {
        do {
            return try directory(writing:false){dir in
                guard let data=try record(dir).bytes else{return .missing}
                return .found(try decode(data))
            }
        } catch Failure.missing {return .missing}
          catch {return .unavailable}
    }
    func save(_ value:String)->Bool {
        guard BrainConfig.acceptsInput(value) else{return false}
        do {
            let encrypted=try encode(value)
            return try directory(writing:true,create:true){dir in
                let original=try record(dir)
                if let prior=original.bytes {_=try decode(prior)}
                try original.save(encrypted,in:dir){try decode($0)==value}
                return true
            }
        } catch{return false}
    }
    func remove()->Bool {
        do{
            return try directory(writing:true){dir in
                guard let old=try record(dir,read:false).identity else{return false}
                // Even a corrupted ciphertext may only be removed explicitly.
                guard try ArchiveID.at(dir,Self.file)==old else{return false}
                return unlinkat(dir,Self.file,0)==0
            }
        }catch{return false}
    }
}
