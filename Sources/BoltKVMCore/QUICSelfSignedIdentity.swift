import Foundation
import Network
import Security

// MARK: - 进程内自签 QUIC 身份（X.509 DER + SecKey）
//
// 历史实现是 fork `/usr/bin/openssl req` + `openssl pkcs12` 生成临时文件，再
// SecPKCS12Import 导入。它有两个问题：每次冷启动多两次子进程 + 临时文件落盘
// （CI 上监听就绪窗口被拉长），且 SecPKCS12Import 的默认行为会把证书/私钥
// 写进登录钥匙串（2026-12-18 清理 725 张 boltkvm-quic 证书的污染源，见
// docs/reports/2026-12-18-quic-identity-keychain-pollution.md）。
//
// 现在直接在进程内生成 RSA-2048 密钥并拼一张自签 X.509 v3 证书：
//   SecKeyCreateRandomKey（kSecAttrIsPermanent=false，不进钥匙串）
//   → 极简 DER 编码 → SecKeyCreateSignature(sha256WithRSA)
//   → SecCertificateCreateWithData → SecIdentityCreate → sec_identity_create
// 全程不写磁盘、不碰钥匙串、不依赖外部 openssl。TLS 1.3 只管链路加密；机器
// 身份仍由其上的应用层 PSK 握手仲裁（客户端 certificateValidator 恒接受）。

/// 极简 DER 编码：只覆盖自签证书需要的类型，避免引入 ASN.1 依赖。
enum DER {
    static func length(_ n: Int) -> Data {
        if n < 0x80 { return Data([UInt8(n)]) }
        var bytes: [UInt8] = []
        var v = n
        while v > 0 {
            bytes.insert(UInt8(v & 0xff), at: 0)
            v >>= 8
        }
        return Data([0x80 | UInt8(bytes.count)] + bytes)
    }

    static func tlv(_ tag: UInt8, _ content: Data) -> Data {
        Data([tag]) + length(content.count) + content
    }

    static func sequence(_ parts: [Data]) -> Data {
        tlv(0x30, parts.reduce(into: Data()) { $0.append($1) })
    }

    static func set(_ parts: [Data]) -> Data {
        tlv(0x31, parts.reduce(into: Data()) { $0.append($1) })
    }

    /// 非负整数的最小大端编码（高位为 1 时补一个 0x00 防止被读成负数）。
    static func integer(_ value: Int) -> Data {
        var bytes: [UInt8] = []
        var v = value
        while v > 0 {
            bytes.insert(UInt8(v & 0xff), at: 0)
            v >>= 8
        }
        return integerBytes(Data(bytes.isEmpty ? [0] : bytes))
    }

    static func integerBytes(_ raw: Data) -> Data {
        var bytes = Array(raw.drop(while: { $0 == 0 }))
        if bytes.isEmpty { bytes = [0] }
        if bytes[0] & 0x80 != 0 { bytes.insert(0, at: 0) }
        return tlv(0x02, Data(bytes))
    }

    static func null() -> Data { Data([0x05, 0x00]) }

    static func oid(_ content: [UInt8]) -> Data { tlv(0x06, Data(content)) }

    static func utf8String(_ s: String) -> Data { tlv(0x0C, Data(s.utf8)) }

    static func octetString(_ d: Data) -> Data { tlv(0x04, d) }

    static func bitString(_ d: Data) -> Data {
        var content = Data([0x00])   // 0 unused bits
        content.append(d)
        return tlv(0x03, content)
    }

    static func utcTime(_ date: Date) -> Data {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyMMddHHmmss'Z'"
        return tlv(0x17, Data(f.string(from: date).utf8))
    }
}

/// X.509 / PKCS#1 里用到的几个固定 OID 的 DER 内容字节（不含 tag/len）。
private enum OIDBytes {
    static let sha256WithRSAEncryption: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x0B]
    static let rsaEncryption: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01]
    static let commonName: [UInt8] = [0x55, 0x04, 0x03]
}

/// 进程内生成一份全新的自签 SecIdentity（2 天有效期）。失败返回 nil。
/// 每次调用都是一份独立密钥/证书，不缓存——缓存与生命周期由
/// Transport.swift 的 QUICIdentityCache 负责。
func makeInProcessSecIdentity(now: Date = Date()) -> SecIdentity? {
    let attrs: [String: Any] = [
        kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
        kSecAttrKeySizeInBits as String: 2048,
        kSecAttrIsPermanent as String: false,
    ]
    var error: Unmanaged<CFError>?
    guard let key = SecKeyCreateRandomKey(attrs as CFDictionary, &error) else {
        log("quic: SecKeyCreateRandomKey failed: \(String(describing: error?.takeRetainedValue()))")
        return nil
    }
    guard let publicKey = SecKeyCopyPublicKey(key),
          let publicDER = SecKeyCopyExternalRepresentation(publicKey, &error) as Data? else {
        log("quic: RSA public key export failed: \(String(describing: error?.takeRetainedValue()))")
        return nil
    }
    return makeSelfSignedIdentity(key: key, publicKeyPKCS1: publicDER, now: now)
}

/// 进程内生成一份全新的自签 QUIC 身份（2 天有效期），直接交给 Network.framework。
/// 失败返回 nil，调用方降级（auto 回 TCP，quic 报错退出）。
func makeInProcessQUICIdentity(now: Date = Date()) -> sec_identity_t? {
    guard let identity = makeInProcessSecIdentity(now: now) else { return nil }
    return sec_identity_create(identity)
}

/// 用给定密钥拼出自签证书并组装成 SecIdentity。拆出来便于单测直接验证 DER。
func makeSelfSignedIdentity(key: SecKey, publicKeyPKCS1: Data, now: Date = Date()) -> SecIdentity? {
    let sigAlg = DER.sequence([DER.oid(OIDBytes.sha256WithRSAEncryption), DER.null()])
    let name = DER.sequence([
        DER.set([DER.sequence([DER.oid(OIDBytes.commonName), DER.utf8String("boltkvm-quic")])])
    ])
    var serialBytes = [UInt8](repeating: 0, count: 12)
    for i in serialBytes.indices { serialBytes[i] = UInt8.random(in: 0...255) }
    serialBytes[0] &= 0x7F
    let validity = DER.sequence([
        DER.utcTime(now),
        DER.utcTime(now.addingTimeInterval(2 * 24 * 3600)),
    ])
    let spki = DER.sequence([
        DER.sequence([DER.oid(OIDBytes.rsaEncryption), DER.null()]),
        DER.bitString(publicKeyPKCS1),
    ])
    let tbs = DER.sequence([
        DER.tlv(0xA0, DER.integer(2)),   // version v3
        DER.integerBytes(Data(serialBytes)),
        sigAlg,
        name,
        validity,
        name,
        spki,
    ])
    guard let signature = SecKeyCreateSignature(key, .rsaSignatureMessagePKCS1v15SHA256,
                                                tbs as CFData, nil) as Data? else {
        log("quic: RSA self-signature failed")
        return nil
    }
    let certDER = DER.sequence([tbs, sigAlg, DER.bitString(signature)])
    guard let certificate = SecCertificateCreateWithData(nil, certDER as CFData) else {
        log("quic: SecCertificateCreateWithData rejected the generated DER")
        return nil
    }
    return SecIdentityCreate(nil, certificate, key)
}
