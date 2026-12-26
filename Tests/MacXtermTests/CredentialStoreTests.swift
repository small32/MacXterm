import XCTest
@testable import MacXterm

final class CredentialStoreTests: XCTestCase {
    func testMemoryStoreRoundtrip() throws {
        let store = MemoryCredentialStore()
        XCTAssertNil(try store.secret(kind: .password, forSession: "A"))
        try store.setSecret("pwd-1", kind: .password, forSession: "A")
        XCTAssertEqual(try store.secret(kind: .password, forSession: "A"), "pwd-1")
        // 覆盖写
        try store.setSecret("pwd-2", kind: .password, forSession: "A")
        XCTAssertEqual(try store.secret(kind: .password, forSession: "A"), "pwd-2")
        // 类型/主键隔离
        XCTAssertNil(try store.secret(kind: .keyPassphrase, forSession: "A"))
        XCTAssertNil(try store.secret(kind: .password, forSession: "B"))
        try store.setSecret("pass-1", kind: .keyPassphrase, forSession: "A")
        XCTAssertEqual(try store.secret(kind: .keyPassphrase, forSession: "A"), "pass-1")
        // 删除单个与全部
        try store.removeSecret(kind: .password, forSession: "A")
        XCTAssertNil(try store.secret(kind: .password, forSession: "A"))
        XCTAssertEqual(try store.secret(kind: .keyPassphrase, forSession: "A"), "pass-1")
        try store.removeAll(forSession: "A")
        XCTAssertNil(try store.secret(kind: .keyPassphrase, forSession: "A"))
        // 删除不存在的键静默成功
        try store.removeSecret(kind: .password, forSession: "none")
    }

    func testKeychainStoreRoundtrip() throws {
        // 使用唯一 service，避免污染真实凭据；结束后清理。
        let service = "com.macxterm.tests.\(UUID().uuidString)"
        let store = KeychainCredentialStore(service: service)
        let key = "Bookmarks\\demo"
        defer { try? store.removeAll(forSession: key) }

        XCTAssertNil(try store.secret(kind: .password, forSession: key))
        try store.setSecret("kc-password", kind: .password, forSession: key)
        XCTAssertEqual(try store.secret(kind: .password, forSession: key), "kc-password")
        // 覆盖写
        try store.setSecret("kc-password-2", kind: .password, forSession: key)
        XCTAssertEqual(try store.secret(kind: .password, forSession: key), "kc-password-2")
        // 私钥口令单独存储
        try store.setSecret("kc-passphrase", kind: .keyPassphrase, forSession: key)
        XCTAssertEqual(try store.secret(kind: .keyPassphrase, forSession: key), "kc-passphrase")
        // 删除
        try store.removeSecret(kind: .password, forSession: key)
        XCTAssertNil(try store.secret(kind: .password, forSession: key))
        XCTAssertEqual(try store.secret(kind: .keyPassphrase, forSession: key), "kc-passphrase")
        try store.removeAll(forSession: key)
        XCTAssertNil(try store.secret(kind: .keyPassphrase, forSession: key))
        // 再次删除不存在项不报错
        try store.removeSecret(kind: .password, forSession: key)
    }

    // MARK: - 凭据不落明文文件

    func testSecretsNotInTSVOrINI() throws {
        var service = makeServiceWithSession()
        let credentials = MemoryCredentialStore()
        let sessionKey = "Bookmarks\\myhost"
        let password = "S3cr3t-P@ssw0rd#99"
        let passphrase = "p4ss-phrase-xyz"
        try service.setPassword(password, forSession: sessionKey, credentials: credentials)
        try service.setKeyPassphrase(passphrase, forSession: sessionKey, credentials: credentials)
        XCTAssertTrue(service.setPrivateKeyPath("/tmp/fake-id-ed25519", forSession: sessionKey))

        // 写 TSV
        let tmpTSV = FileManager.default.temporaryDirectory
            .appendingPathComponent("mx-p4-secret-\(UUID().uuidString).tsv")
        defer { try? FileManager.default.removeItem(at: tmpTSV) }
        try service.store.save(to: tmpTSV)
        let tsvText = try String(contentsOf: tmpTSV, encoding: .utf8)
        // 导出 INI
        let exported = try service.exportINI()
        let iniText = String(data: exported.data, encoding: .utf8) ?? ""

        for secret in [password, passphrase] {
            XCTAssertFalse(tsvText.contains(secret), "TSV 不应包含凭据")
            XCTAssertFalse(iniText.contains(secret), "INI 不应包含凭据")
            XCTAssertFalse(tsvText.contains(Data(secret.utf8).base64EncodedString()), "TSV 不应包含凭据（base64）")
        }
        // 非敏感字段可以落 TSV：私钥路径、会话本身
        XCTAssertTrue(tsvText.contains("/tmp/fake-id-ed25519"))
        XCTAssertTrue(tsvText.contains("myhost"))
        // 凭据只能从凭据存储读回
        XCTAssertEqual(try service.password(forSession: sessionKey, credentials: credentials), password)
        XCTAssertEqual(try service.keyPassphrase(forSession: sessionKey, credentials: credentials), passphrase)
    }

    // MARK: - SessionService 与凭据衔接

    func testSSHConfigPasswordFromCredentialStore() throws {
        var service = makeServiceWithSession()
        let credentials = MemoryCredentialStore()
        try service.setPassword("hunter2", forSession: "Bookmarks\\myhost", credentials: credentials)
        let config = try service.sshConfig(forSession: "Bookmarks\\myhost", credentials: credentials)
        XCTAssertEqual(config.host, "10.0.0.1")
        XCTAssertEqual(config.port, 22)
        XCTAssertEqual(config.user, "user")
        XCTAssertEqual(config.authMethod, .password("hunter2"))
        // 密码优先于私钥
        service.setPrivateKeyPath("/tmp/key", forSession: "Bookmarks\\myhost")
        let config2 = try service.sshConfig(forSession: "Bookmarks\\myhost", credentials: credentials)
        XCTAssertEqual(config2.authMethod, .password("hunter2"))
    }

    func testSSHConfigPrivateKeyWithPassphrase() throws {
        var service = makeServiceWithSession()
        let credentials = MemoryCredentialStore()
        XCTAssertTrue(service.setPrivateKeyPath("/tmp/id_ed25519", forSession: "Bookmarks\\myhost"))
        try service.setKeyPassphrase("phrase", forSession: "Bookmarks\\myhost", credentials: credentials)
        let config = try service.sshConfig(forSession: "Bookmarks\\myhost", credentials: credentials)
        XCTAssertEqual(config.authMethod, .privateKey(path: "/tmp/id_ed25519", passphrase: "phrase"))

        // 无口令私钥：passphrase 为 nil
        let credentials2 = MemoryCredentialStore()
        let config2 = try service.sshConfig(forSession: "Bookmarks\\myhost", credentials: credentials2)
        XCTAssertEqual(config2.authMethod, .privateKey(path: "/tmp/id_ed25519", passphrase: nil))

        // 清除私钥路径且无密码 → .custom
        XCTAssertTrue(service.setPrivateKeyPath(nil, forSession: "Bookmarks\\myhost"))
        let config3 = try service.sshConfig(forSession: "Bookmarks\\myhost", credentials: credentials2)
        XCTAssertEqual(config3.authMethod, .custom)
    }

    func testSSHConfigArgumentOverrideAndErrors() throws {
        var service = makeServiceWithSession()
        let credentials = MemoryCredentialStore()
        // 参数显式指定私钥路径（不写 session.options）
        let config = try service.sshConfig(forSession: "Bookmarks\\myhost", credentials: credentials,
                                           privateKeyPath: "/tmp/override_key")
        XCTAssertEqual(config.authMethod, .privateKey(path: "/tmp/override_key", passphrase: nil))
        XCTAssertNil(service.store.sessions["Bookmarks\\myhost"]?.options[SessionService.privateKeyPathOption])
        // 不存在的会话
        XCTAssertThrowsError(try service.sshConfig(forSession: "Bookmarks\\missing", credentials: credentials))
        // 缺少主机
        var noHost = Session(name: "empty", kind: .ssh, host: "", port: 22)
        noHost.conn.user = "u"
        service.store.add(noHost)
        XCTAssertThrowsError(try service.sshConfig(forSession: "empty", credentials: credentials))
        // 缺少用户
        var noUser = Session(name: "nouser", kind: .ssh, host: "10.0.0.1", port: 22)
        noUser.conn.user = nil
        service.store.add(noUser)
        XCTAssertThrowsError(try service.sshConfig(forSession: "nouser", credentials: credentials))
    }

    func testSetCredentialUnknownSessionThrows() {
        let service = makeServiceWithSession()
        let credentials = MemoryCredentialStore()
        XCTAssertThrowsError(try service.setPassword("p", forSession: "Bookmarks\\nope", credentials: credentials))
        XCTAssertThrowsError(try service.setKeyPassphrase("p", forSession: "Bookmarks\\nope", credentials: credentials))
        XCTAssertNil(try? service.password(forSession: "Bookmarks\\nope", credentials: credentials) ?? nil)
    }

    func testRemoveSessionRemovesCredentials() throws {
        var service = makeServiceWithSession()
        let credentials = MemoryCredentialStore()
        let key = "Bookmarks\\myhost"
        try service.setPassword("p", forSession: key, credentials: credentials)
        try service.setKeyPassphrase("pp", forSession: key, credentials: credentials)
        let removed = try service.removeSession(key, credentials: credentials)
        XCTAssertTrue(removed)
        XCTAssertTrue(service.store.list().isEmpty)
        XCTAssertNil(try credentials.secret(kind: .password, forSession: key))
        XCTAssertNil(try credentials.secret(kind: .keyPassphrase, forSession: key))
        XCTAssertFalse(try service.removeSession(key, credentials: credentials))
    }

    // MARK: - 辅助

    private func makeServiceWithSession() -> SessionService {
        let ssh27 = "#109#0%10.0.0.1%22%user%%-1%-1%%%%%0%0%0%%%-1%0%0%0%%1080%%0%0%1%#MobaFont%10%0%0%0%15%236,236,236%30,30,30%180,180,192%0%-1%0%%xterm%-1%0%_Std_Colors_0_%80%24%0%1%-1%<none>%%0%0%-1%-1#0# #-1"
        var service = SessionService()
        var s = Session(path: SessionPath.parse("Bookmarks\\myhost"), name: "myhost", kind: .ssh,
                        conn: ConnectionParams(host: "10.0.0.1", port: 22, user: "user"))
        s.options["moba.bookmark"] = ssh27
        service.store.add(s)
        return service
    }
}
