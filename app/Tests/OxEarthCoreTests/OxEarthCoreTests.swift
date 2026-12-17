import CoreGraphics
import CryptoKit
import Foundation
import OxEarthCore
import Testing

@Suite("OxEarthCore Protocol & Security Tests")
struct OxEarthCoreTests {
    @Test("OwnerProof HMAC-SHA256 roundtrip, role separation, and rejection")
    func ownerProofRoundtripAndRoleSeparation() {
        let token = OwnerProof.randomHex(bytes: 32)
        let nonce = OwnerProof.randomHex(bytes: 16)
        let clientProof = OwnerProof.compute(token: token, role: "client", nonce: nonce)

        #expect(clientProof.count == 64)
        #expect(OwnerProof.verify(token: token, role: "client", nonce: nonce, proof: clientProof))
        #expect(!OwnerProof.verify(token: token, role: "brain", nonce: nonce, proof: clientProof))
        #expect(!OwnerProof.verify(token: "wrong-token-that-is-at-least-32-chars-long", role: "client", nonce: nonce, proof: clientProof))
        #expect(!OwnerProof.verify(token: token, role: "client", nonce: "short", proof: clientProof))
    }

    @Test("RectBox center geometry and dictionary encoding")
    func rectBoxGeometry() {
        let box = RectBox(x: 100, y: 200, w: 80, h: 40)
        #expect(box.centerX == 140)
        #expect(box.centerY == 220)
        let dict = box.toDictionary()
        #expect((dict["x"] as? Int) == 100)
        #expect((dict["y"] as? Int) == 200)
        #expect((dict["w"] as? Int) == 80)
        #expect((dict["h"] as? Int) == 40)
    }

    @Test("v2 OrbitSummary, OrbitStepSummary, SixClocks decoding from exact Python wire JSON")
    func orbitSummaryDecoding() throws {
        // Exact JSON shape emitted by Python `OrbitTask.to_dict()` & `OrbitStep.to_dict()`
        let pythonDoneJSON = """
        {
          "orbit_id": "orbit-a1b2c3d4",
          "prompt": "Search weather in Chrome",
          "lane": "native",
          "mode": "background",
          "status": "done",
          "summary": "64°F and sunny in San Francisco.",
          "llm_calls": 2,
          "steps": [
            {
              "index": 1,
              "command": "ax_fill",
              "lane": "native",
              "intent": "Fill search box",
              "elapsed_ms": 420,
              "ok": true,
              "verified": true,
              "verified_value": "weather today",
              "detail": "AX filled · verified"
            },
            {
              "index": 2,
              "command": "open_url",
              "lane": "native",
              "intent": "Open forecast",
              "elapsed_ms": 180,
              "ok": true,
              "verified": false,
              "detail": "Opened"
            },
            {
              "index": 3,
              "command": "click",
              "lane": "native",
              "intent": "Click missing button",
              "elapsed_ms": 90,
              "ok": false,
              "verified": false,
              "detail": "Not found"
            }
          ],
          "clocks": {
            "endpoint_ms": 110,
            "feedback_ms": 220,
            "action_ms": 420,
            "done_ms": 1240
          }
        }
        """
        let decoded = try JSONDecoder().decode(OrbitSummary.self, from: Data(pythonDoneJSON.utf8))
        #expect(decoded.id == "orbit-a1b2c3d4")
        #expect(decoded.isActive == false)
        #expect(decoded.laneBadge == "Desktop")
        #expect(decoded.statusText == "64°F and sunny in San Francisco.")
        #expect(decoded.answer == "64°F and sunny in San Francisco.")
        #expect(decoded.elapsedMs == 1240)
        #expect(decoded.steps.count == 3)

        #expect(decoded.steps[0].id == "step-1")
        #expect(decoded.steps[0].label == "Fill search box")
        #expect(decoded.steps[0].status == "verified")
        #expect(decoded.steps[0].verified == true)
        #expect(decoded.steps[0].verifiedValue == "weather today")
        #expect(decoded.steps[0].formattedClock == "0.4 s")

        #expect(decoded.steps[1].id == "step-2")
        #expect(decoded.steps[1].status == "done")

        #expect(decoded.steps[2].id == "step-3")
        #expect(decoded.steps[2].status == "failed")
        #expect(decoded.clocks?.actionMs == 420)
        #expect(decoded.clocks?.doneMs == 1240)

        // Queued CDP orbit with only action_ms clock
        let queuedJSON = """
        {
          "orbit_id": "orbit-deadbeef",
          "prompt": "Check CI status",
          "lane": "cdp",
          "mode": "background",
          "status": "queued",
          "summary": "Waiting in queue",
          "steps": [],
          "clocks": {
            "action_ms": 310
          }
        }
        """
        let queued = try JSONDecoder().decode(OrbitSummary.self, from: Data(queuedJSON.utf8))
        #expect(queued.isActive == true)
        #expect(queued.laneBadge == "Browser")
        #expect(queued.answer == nil)
        #expect(queued.elapsedMs == 310)
    }

    @Test("v2 WatcherSummary and ChromeProfileInfo decoding from exact Python wire JSON")
    func watcherAndProfileDecoding() throws {
        // Exact JSON shape emitted by Python `AmbientWatcher.to_dict()`
        let activeWatcherJSON = """
        {
          "watch_id": "watch-9f8e7d6c",
          "name": "Build Status",
          "source": "frame",
          "condition": "Turns green",
          "auto_action": "Notify me",
          "active": true,
          "checks": 64,
          "triggers": 1,
          "llm_calls": 2,
          "last_change": "2026-12-17T00:00:00Z"
        }
        """
        let watcher = try JSONDecoder().decode(WatcherSummary.self, from: Data(activeWatcherJSON.utf8))
        #expect(watcher.id == "watch-9f8e7d6c")
        #expect(watcher.actionPrompt == "Notify me")
        #expect(watcher.target == "frame")
        #expect(watcher.active == true)
        #expect(watcher.isActive == true)
        #expect(watcher.state == "triggered")
        #expect(watcher.checksCount == 64)
        #expect(watcher.triggersCount == 1)
        #expect(watcher.llmCalls == 2)
        #expect(watcher.lastChangeAt == "2026-12-17T00:00:00Z")

        let stoppedWatcherJSON = """
        {
          "watch_id": "watch-00001111",
          "name": "Old Watch",
          "source": "frame",
          "condition": "Done",
          "auto_action": "Alert",
          "active": false,
          "checks": 12,
          "triggers": 0,
          "llm_calls": 0
        }
        """
        let stopped = try JSONDecoder().decode(WatcherSummary.self, from: Data(stoppedWatcherJSON.utf8))
        #expect(stopped.active == false)
        #expect(stopped.isActive == false)
        #expect(stopped.state == "stopped")

        // Exact ChromeProfileInfo `dir` key parity with Python `_get_live_profiles()`
        let profileJSON = """
        {
          "dir": "Profile 1",
          "name": "Work",
          "email": "user@example.com",
          "gaia_name": "User"
        }
        """
        let profile = try JSONDecoder().decode(ChromeProfileInfo.self, from: Data(profileJSON.utf8))
        #expect(profile.directory == "Profile 1")
        #expect(profile.displayLabel == "Work (user@example.com)")
        #expect(profile.id == "Profile 1")
        let dict = profile.toDictionary()
        #expect((dict["dir"] as? String) == "Profile 1")
        #expect(dict["directory"] == nil)
    }
}

@Suite("DrawGeometry Guide ink placement")
struct DrawGeometryTests {
    private let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
    private let labelSize = CGSize(width: 180, height: 44)

    @Test("placeOnElement keeps tiny buttons tiny and adds normal padding to big ones")
    func placeOnElementDynamicSizing() {
        let tiny = DrawGeometry.placeOnElement(elementFrame: CGRect(x: 100, y: 100, width: 10, height: 10))
        #expect(tiny.width < 24 && tiny.height < 24)
        #expect(tiny.width > 10)
        #expect(tiny.midX == 105 && tiny.midY == 105)

        let normal = DrawGeometry.placeOnElement(elementFrame: CGRect(x: 200, y: 300, width: 120, height: 40))
        #expect(normal == CGRect(x: 196, y: 296, width: 128, height: 48))

        // A frame reported upside down is standardized first.
        let flipped = DrawGeometry.placeOnElement(elementFrame: CGRect(x: 320, y: 340, width: -120, height: -40))
        #expect(flipped == normal)
        #expect(DrawGeometry.placeOnElement(elementFrame: CGRect(x: CGFloat.nan, y: 0, width: 10, height: 10)).isNull)
    }

    @Test("placeCircle circumscribes the control so its corners are not clipped, without a forced minimum size")
    func circleCoversCorners() {
        let element = CGRect(x: 300, y: 300, width: 160, height: 32)
        let circle = DrawGeometry.placeCircle(elementFrame: element)
        let a = circle.width / 2, b = circle.height / 2
        for corner in [CGPoint(x: element.minX, y: element.minY), CGPoint(x: element.maxX, y: element.maxY)] {
            let nx = (corner.x - circle.midX) / a, ny = (corner.y - circle.midY) / b
            #expect(nx * nx + ny * ny < 1)
        }
        #expect(circle.midX == element.midX && circle.midY == element.midY)

        let tiny = DrawGeometry.placeCircle(elementFrame: CGRect(x: 100, y: 100, width: 10, height: 10))
        #expect(tiny.width < 24 && tiny.height < 24)
        #expect(tiny.width > 10 * CGFloat(2).squareRoot())
        #expect(DrawGeometry.placeCircle(elementFrame: CGRect(x: CGFloat.infinity, y: 0, width: 4, height: 4)).isNull)
    }

    @Test("placeLabel goes beside, then under, then over, and never covers the target or leaves the screen")
    func placeLabelOrder() {
        let mid = CGRect(x: 600, y: 400, width: 120, height: 40)
        let beside = DrawGeometry.placeLabel(for: mid, labelSize: labelSize, in: screen)
        #expect(beside.minX == mid.maxX + DrawGeometry.labelGap)
        #expect(!beside.intersects(mid) && screen.contains(beside))

        // No room on the right: it flips to the left side.
        let nearRight = CGRect(x: 1350, y: 400, width: 80, height: 40)
        let left = DrawGeometry.placeLabel(for: nearRight, labelSize: labelSize, in: screen)
        #expect(left.maxX == nearRight.minX - DrawGeometry.labelGap)

        // A full-width bar leaves no side room, so the label goes under it.
        let bar = CGRect(x: 0, y: 100, width: 1440, height: 40)
        let under = DrawGeometry.placeLabel(for: bar, labelSize: labelSize, in: screen)
        #expect(under.minY == bar.maxY + DrawGeometry.labelGap)

        // A full-width bar at the bottom has nothing under it, so the label goes over it.
        let bottomBar = CGRect(x: 0, y: 820, width: 1440, height: 80)
        let over = DrawGeometry.placeLabel(for: bottomBar, labelSize: labelSize, in: screen)
        #expect(over.maxY == bottomBar.minY - DrawGeometry.labelGap)
        #expect(!over.intersects(bottomBar) && screen.contains(over))
    }

    @Test("placeLabel avoids other ink and clamps to the screen when there is no free spot")
    func placeLabelCollisions() {
        let target = CGRect(x: 600, y: 400, width: 120, height: 40)
        let badge = CGRect(x: 730, y: 395, width: 70, height: 50)
        let avoided = DrawGeometry.placeLabel(for: target, labelSize: labelSize, in: screen, avoiding: [badge])
        #expect(!avoided.intersects(badge) && !avoided.intersects(target))

        let everything = DrawGeometry.placeLabel(for: screen, labelSize: labelSize, in: screen)
        #expect(screen.contains(everything))
        #expect(everything.size == labelSize)

        let corner = CGRect(x: 0, y: 0, width: 30, height: 20)
        let clamped = DrawGeometry.placeLabel(for: corner, labelSize: labelSize, in: screen)
        #expect(screen.contains(clamped) && !clamped.intersects(corner))
    }

    @Test("arrowEndpoint stops short of the control's edge")
    func arrowStopsAtEdge() {
        let target = CGRect(x: 100, y: 90, width: 40, height: 20)
        let end = DrawGeometry.arrowEndpoint(from: CGPoint(x: 0, y: 100), to: target, gap: 4)
        #expect(abs(end.x - 96) < 0.001 && abs(end.y - 100) < 0.001)
        #expect(!target.contains(end))
        let inside = DrawGeometry.arrowEndpoint(from: CGPoint(x: 120, y: 100), to: target)
        #expect(inside == CGPoint(x: target.midX, y: target.midY))
    }

    @Test("Guide steps build a ring, a Step pill and a label card; erase and replace edit the list")
    func buildAndMergeAnnotations() throws {
        let send = CGRect(x: 400, y: 500, width: 96, height: 36)
        let step = DrawGeometry.makeAnnotations(
            shape: "highlight", target: send, point: nil, arrowFrom: nil,
            label: "1. Click Send", stepNumber: 1, idPrefix: "g1"
        )
        #expect(step.map(\.kind) == [.highlight, .step, .card])
        #expect(step[1].label == "Step 1")
        #expect(step[2].label == "Click Send")
        #expect(step[0].rect == DrawGeometry.placeOnElement(elementFrame: send))

        let arrow = DrawGeometry.makeAnnotations(
            shape: "arrow", target: nil, point: CGPoint(x: 50, y: 60),
            arrowFrom: CGPoint(x: 10, y: 10), label: "", stepNumber: nil, idPrefix: "a"
        )
        #expect(arrow.count == 1 && arrow[0].kind == .arrow)
        #expect(arrow[0].arrowFrom == CGPoint(x: 10, y: 10))
        #expect(DrawGeometry.makeAnnotations(shape: "circle", target: nil, point: nil, arrowFrom: nil, label: "x", stepNumber: nil).isEmpty)

        var list = DrawGeometry.apply(step, to: [])
        list = DrawGeometry.apply(arrow, to: list)
        #expect(list.count == 4)

        // The same id replaces in place instead of stacking.
        var moved = step[0]
        moved.rect = CGRect(x: 0, y: 0, width: 10, height: 10)
        #expect(DrawGeometry.apply([moved], to: list).count == 4)

        let wipeSend = DrawAnnotation(kind: .erase, rect: send)
        let afterRegionErase = DrawGeometry.apply([wipeSend], to: list)
        #expect(afterRegionErase.map(\.id) == ["a-shape"])

        let wipeAll = DrawAnnotation(kind: .erase, rect: .zero)
        #expect(DrawGeometry.apply([wipeAll], to: list).isEmpty)

        let flood = (0..<100).map { DrawAnnotation(id: "n\($0)", kind: .box, rect: CGRect(x: $0, y: 0, width: 1, height: 1)) }
        #expect(DrawGeometry.apply(flood, to: []).count == DrawGeometry.maxAnnotations)
    }
}

@Suite("UpdateCheck signed updates")
struct UpdateCheckTests {
    private func signedManifest(
        key: Curve25519.Signing.PrivateKey,
        version: String = "0.3.1",
        url: String = "https://releases.oxearth.dev/OxEarth-0.3.1.zip",
        payload: Data = Data("oxearth-update".utf8),
        notes: String = "Faster Guide mode."
    ) throws -> ReleaseManifest {
        let unsigned = ReleaseManifest(
            version: version, downloadURL: url, sha256: UpdateCheck.sha256Hex(of: payload), signatureBase64: "", releaseNotes: notes
        )
        let signature = try key.signature(for: UpdateCheck.signedMessage(for: unsigned))
        return ReleaseManifest(
            version: version, downloadURL: url, sha256: unsigned.sha256,
            signatureBase64: signature.base64EncodedString(), releaseNotes: notes
        )
    }

    @Test("SemVer comparison follows SemVer 2.0 precedence and rejects junk")
    func semverComparison() {
        #expect(UpdateCheck.isNewer("0.3.1", than: "0.3.0"))
        #expect(UpdateCheck.isNewer("0.10.0", than: "0.9.9"))
        #expect(UpdateCheck.isNewer("v1.0.0", than: "1.0.0-rc.1"))
        #expect(UpdateCheck.isNewer("1.2", than: "1.1.9"))
        #expect(!UpdateCheck.isNewer("0.3.0", than: UpdateCheck.appVersion))
        #expect(!UpdateCheck.isNewer("0.2.9", than: "0.3.0"))
        #expect(!UpdateCheck.isNewer("not-a-version", than: "0.3.0"))
        #expect(!UpdateCheck.isNewer("1.0.0", than: ""))

        let ordered = ["1.0.0-alpha", "1.0.0-alpha.1", "1.0.0-beta", "1.0.0-beta.2", "1.0.0-beta.11", "1.0.0-rc.1", "1.0.0"]
        for (older, newer) in zip(ordered, ordered.dropFirst()) {
            #expect(UpdateCheck.isNewer(newer, than: older))
            #expect(!UpdateCheck.isNewer(older, than: newer))
        }
        #expect(!UpdateCheck.isNewer("1.0.0+build9", than: "1.0.0+build1"))
    }

    @Test("Only plain HTTPS download addresses are accepted")
    func httpsOnlyDownloadURLs() throws {
        let ok = try UpdateCheck.validatedDownloadURL("https://releases.oxearth.dev/OxEarth-0.3.1.zip")
        #expect(ok.scheme == "https")
        #expect(throws: UpdateCheckError.insecureURL) { try UpdateCheck.validatedDownloadURL("http://releases.oxearth.dev/a.zip") }
        #expect(throws: UpdateCheckError.insecureURL) { try UpdateCheck.validatedDownloadURL("file:///tmp/a.zip") }
        #expect(throws: UpdateCheckError.invalidURL) { try UpdateCheck.validatedDownloadURL("https://user:pw@releases.oxearth.dev/a.zip") }
        #expect(throws: UpdateCheckError.invalidURL) { try UpdateCheck.validatedDownloadURL("https://127.0.0.1/a.zip") }
        #expect(throws: UpdateCheckError.invalidURL) { try UpdateCheck.validatedDownloadURL("https://releases.oxearth.dev:8443/a.zip") }
        #expect(throws: UpdateCheckError.invalidURL) { try UpdateCheck.validatedDownloadURL("https://releases.oxearth.dev/a b.zip") }
        #expect(throws: UpdateCheckError.invalidURL) { try UpdateCheck.validatedDownloadURL("") }
    }

    @Test("SHA-256 matches the known vector and catches a changed byte")
    func checksum() throws {
        let abc = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        #expect(UpdateCheck.sha256Hex(of: Data("abc".utf8)) == abc)
        try UpdateCheck.verifySHA256(data: Data("abc".utf8), expectedHex: abc.uppercased())
        #expect(throws: UpdateCheckError.checksumMismatch) { try UpdateCheck.verifySHA256(data: Data("abd".utf8), expectedHex: abc) }
        #expect(throws: UpdateCheckError.invalidChecksum) { try UpdateCheck.verifySHA256(data: Data("abc".utf8), expectedHex: "1234") }

        let file = FileManager.default.temporaryDirectory.appendingPathComponent("oxearth-sha-\(UUID().uuidString)")
        try Data("abc".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(try UpdateCheck.sha256Hex(ofFileAt: file) == abc)
    }

    @Test("Ed25519 signature binds version, address, checksum and notes")
    func signatureVerification() throws {
        let key = Curve25519.Signing.PrivateKey()
        let manifest = try signedManifest(key: key)
        let url = try UpdateCheck.verify(manifest, currentVersion: "0.3.0", publicKey: key.publicKey)
        #expect(url.absoluteString == manifest.downloadURL)

        let stranger = Curve25519.Signing.PrivateKey()
        #expect(throws: UpdateCheckError.signatureMismatch) { try UpdateCheck.verify(manifest, currentVersion: "0.3.0", publicKey: stranger.publicKey) }

        let swappedURL = ReleaseManifest(version: manifest.version, downloadURL: "https://evil.example/OxEarth.zip", sha256: manifest.sha256, signatureBase64: manifest.signatureBase64, releaseNotes: manifest.releaseNotes)
        #expect(throws: UpdateCheckError.signatureMismatch) { try UpdateCheck.verify(swappedURL, currentVersion: "0.3.0", publicKey: key.publicKey) }

        let swappedNotes = ReleaseManifest(version: manifest.version, downloadURL: manifest.downloadURL, sha256: manifest.sha256, signatureBase64: manifest.signatureBase64, releaseNotes: "Free money")
        #expect(throws: UpdateCheckError.signatureMismatch) { try UpdateCheck.verify(swappedNotes, currentVersion: "0.3.0", publicKey: key.publicKey) }

        let badBase64 = ReleaseManifest(version: manifest.version, downloadURL: manifest.downloadURL, sha256: manifest.sha256, signatureBase64: "***", releaseNotes: manifest.releaseNotes)
        #expect(throws: UpdateCheckError.invalidSignature) { try UpdateCheck.verify(badBase64, currentVersion: "0.3.0", publicKey: key.publicKey) }

        // A correctly signed but same-or-older release is still refused (no downgrade).
        #expect(throws: UpdateCheckError.notNewer) { try UpdateCheck.verify(manifest, currentVersion: "0.3.1", publicKey: key.publicKey) }
        // A correctly signed plain-HTTP address is refused too.
        let insecure = try signedManifest(key: key, url: "http://releases.oxearth.dev/OxEarth-0.3.1.zip")
        #expect(throws: UpdateCheckError.insecureURL) { try UpdateCheck.verify(insecure, currentVersion: "0.3.0", publicKey: key.publicKey) }
    }

    @Test("Public keys and manifests decode from their wire formats")
    func wireFormats() throws {
        let key = Curve25519.Signing.PrivateKey()
        let parsed = try UpdateCheck.publicKey(base64: key.publicKey.rawRepresentation.base64EncodedString())
        #expect(parsed.rawRepresentation == key.publicKey.rawRepresentation)
        #expect(throws: UpdateCheckError.invalidPublicKey) { try UpdateCheck.publicKey(base64: "AAAA") }

        let snake = Data("""
        {"version":"0.4.0","download_url":"https://releases.oxearth.dev/a.zip","sha256":"\(String(repeating: "a", count: 64))","signature_base64":"c2ln","release_notes":"Hi"}
        """.utf8)
        let camel = Data("""
        {"version":"0.4.0","downloadURL":"https://releases.oxearth.dev/a.zip","sha256":"\(String(repeating: "a", count: 64))","signatureBase64":"c2ln"}
        """.utf8)
        let fromSnake = try UpdateCheck.decodeManifest(snake)
        #expect(fromSnake.releaseNotes == "Hi")
        #expect(try UpdateCheck.decodeManifest(camel).downloadURL == fromSnake.downloadURL)
        #expect(throws: UpdateCheckError.invalidManifest) { try UpdateCheck.decodeManifest(Data("{\"version\":\"1.0.0\"}".utf8)) }
        #expect(throws: UpdateCheckError.invalidManifest) { try UpdateCheck.decodeManifest(Data(count: UpdateCheck.maxManifestBytes + 1)) }
    }
}
