import CryptoKit
import Foundation
import Testing
@testable import PanelLink

@Suite("Политика сна (SleepPolicy)")
struct SleepPolicyTests {

    @Test("учитывает режимы default, always и registered")
    func evaluatesBasicModes() {
        #expect(SleepPolicy(mode: "default").shouldHold(offlineByChoice: false, registered: false, localMinutes: 12 * 60))
        #expect(!SleepPolicy(mode: "default").shouldHold(offlineByChoice: true, registered: true, localMinutes: 12 * 60))

        #expect(SleepPolicy(mode: "always").shouldHold(offlineByChoice: true, registered: false, localMinutes: 12 * 60))

        #expect(!SleepPolicy(mode: "registered").shouldHold(offlineByChoice: false, registered: false, localMinutes: 12 * 60))
        #expect(SleepPolicy(mode: "registered").shouldHold(offlineByChoice: false, registered: true, localMinutes: 12 * 60))
        #expect(!SleepPolicy(mode: "registered").shouldHold(offlineByChoice: true, registered: true, localMinutes: 12 * 60))
    }

    @Test("рабочее время в пределах суток: [start, end)")
    func evaluatesDaytimeWorkHours() {
        let policy = SleepPolicy(mode: "work_hours", start: "09:00", end: "18:00")
        #expect(policy.isValid)
        #expect(!policy.shouldHold(offlineByChoice: false, registered: true, localMinutes: 8 * 60 + 59))
        #expect(policy.shouldHold(offlineByChoice: true, registered: false, localMinutes: 9 * 60))
        #expect(policy.shouldHold(offlineByChoice: true, registered: false, localMinutes: 17 * 60 + 59))
        #expect(!policy.shouldHold(offlineByChoice: false, registered: true, localMinutes: 18 * 60))
    }

    @Test("рабочее время может переходить через полночь")
    func evaluatesOvernightWorkHours() {
        let policy = SleepPolicy(mode: "work_hours", start: "22:00", end: "06:00")
        #expect(policy.isValid)
        #expect(!policy.shouldHold(offlineByChoice: false, registered: false, localMinutes: 21 * 60 + 59))
        #expect(policy.shouldHold(offlineByChoice: false, registered: false, localMinutes: 22 * 60))
        #expect(policy.shouldHold(offlineByChoice: false, registered: false, localMinutes: 2 * 60))
        #expect(!policy.shouldHold(offlineByChoice: false, registered: false, localMinutes: 6 * 60))
    }

    @Test("некорректные политики отвергаются")
    func validatesPolicy() {
        #expect(SleepPolicy(mode: "default").isValid)
        #expect(SleepPolicy(mode: "always").isValid)
        #expect(SleepPolicy(mode: "registered").isValid)
        #expect(!SleepPolicy(mode: "unknown").isValid)
        #expect(!SleepPolicy(mode: "always", start: "09:00", end: nil).isValid)
        #expect(!SleepPolicy(mode: "work_hours", start: "09:00", end: "09:00").isValid)
        #expect(!SleepPolicy(mode: "work_hours", start: "25:00", end: "06:00").isValid)
        #expect(!SleepPolicy(mode: "work_hours", start: "9:00", end: "18:00").isValid)
        #expect(!SleepPolicy(mode: "work_hours", start: nil, end: "18:00").isValid)
    }

    @Test("MachineConfig.verified разбирает sleep_policy и отбрасывает битую без падения")
    func parsesSleepPolicyFromWire() throws {
        let signingKey = Curve25519.Signing.PrivateKey()
        let machine = MachineKeyPair()

        let validBlob = try sealConfig(
            signingKey: signingKey,
            machine: machine,
            extraWireJSON: #","sleep_policy":{"mode":"work_hours","start":"08:30","end":"19:00"}"#
        )
        let validConfig = try MachineConfig.verified(
            validBlob,
            publicKey: signingKey.publicKey,
            installationID: "inst-1",
            keyPair: machine
        )
        #expect(validConfig.sleepPolicy == SleepPolicy(mode: "work_hours", start: "08:30", end: "19:00"))

        let invalidBlob = try sealConfig(
            signingKey: signingKey,
            machine: machine,
            extraWireJSON: #","sleep_policy":{"mode":"work_hours","start":"bad","end":"19:00"}"#
        )
        let invalidConfig = try MachineConfig.verified(
            invalidBlob,
            publicKey: signingKey.publicKey,
            installationID: "inst-1",
            keyPair: machine
        )
        #expect(invalidConfig.sleepPolicy == nil)

        let wrongTypeBlob = try sealConfig(
            signingKey: signingKey,
            machine: machine,
            extraWireJSON: #","sleep_policy":"disabled""#
        )
        let wrongTypeConfig = try MachineConfig.verified(
            wrongTypeBlob,
            publicKey: signingKey.publicKey,
            installationID: "inst-1",
            keyPair: machine
        )
        #expect(wrongTypeConfig.sleepPolicy == nil)
        #expect(wrongTypeConfig.number == "101")
    }

    @Test("старый сохранённый MachineConfig без sleepPolicy читается как nil")
    func decodesStoredConfigWithoutSleepPolicy() throws {
        let config = MachineConfig(
            installationID: "a",
            revision: 4,
            issuedAt: Date(timeIntervalSince1970: 0),
            employee: "С",
            number: "101",
            sipPassword: "p",
            workFormat: "office",
            presetID: "x",
            presetName: "М",
            adminPassword: "",
            sleepPolicy: SleepPolicy(mode: "registered")
        )
        let encoded = try JSONEncoder().encode(config)
        #expect(try JSONDecoder().decode(MachineConfig.self, from: encoded) == config)

        var json = try JSONSerialization.jsonObject(with: encoded) as! [String: Any]
        json.removeValue(forKey: "sleepPolicy")
        let old = try JSONDecoder().decode(MachineConfig.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(old.sleepPolicy == nil)
    }

    private func sealConfig(
        signingKey: Curve25519.Signing.PrivateKey,
        machine: MachineKeyPair,
        extraWireJSON: String
    ) throws -> Data {
        let plain = Data("""
            {"employee":"Иванов","number":"101","sip_password":"secret",            "work_format":"office","preset_id":"p1","preset_name":"P","admin_password":""\(extraWireJSON)}
            """.utf8)
        let machinePub = try Curve25519.KeyAgreement.PublicKey(
            rawRepresentation: Data(base64Encoded: machine.publicKeyBase64)!
        )
        let ephemeral = Curve25519.KeyAgreement.PrivateKey()
        let shared = try ephemeral.sharedSecretFromKeyAgreement(with: machinePub)
        let salt = ephemeral.publicKey.rawRepresentation + machinePub.rawRepresentation
        let key = shared.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: salt,
            sharedInfo: Data("elitesip.pair.v1".utf8),
            outputByteCount: 32
        )
        let box = try AES.GCM.seal(plain, using: key, authenticating: Data("ESIPP1".utf8))
        let sealed = ephemeral.publicKey.rawRepresentation + Data(box.nonce) + box.ciphertext + box.tag

        let payload = Data("""
            {"format":1,"installation_id":"inst-1","revision":5,            "issued_at":"2026-12-03T12:00:00Z","sealed":"\(sealed.base64EncodedString())"}
            """.utf8)
        let signature = try signingKey.signature(for: payload)
        return Data("""
            {"payload":"\(payload.base64EncodedString())","signature":"\(signature.base64EncodedString())"}
            """.utf8)
    }
}
