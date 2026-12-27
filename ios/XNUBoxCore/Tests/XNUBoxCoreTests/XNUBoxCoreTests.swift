import Foundation
import MachO
import XCTest
@testable import XNUBoxCore

final class XNUBoxCoreTests: XCTestCase {
    // MARK: - Gap 1: PackageManager, Synthetic .deb, Tar Path Traversal Guard, Uninstall

    func testDebianPackagesParser() {
        let index = """
        Package: curl
        Version: 8.7.1-1
        Architecture: iphoneos-arm64
        Depends: libcurl4 (>= 8.7.1), ca-certificates
        Filename: pool/main/c/curl/curl_8.7.1-1_iphoneos-arm64.deb
        Size: 123456
        SHA256: abcdef0123456789
        Description: command line tool for transferring data
         Supports HTTP, HTTPS, FTP and more.

        """
        let pkgs = PackageManager.parseDebianPackagesIndex(index)
        XCTAssertEqual(pkgs.count, 1)
        XCTAssertEqual(pkgs[0].name, "curl")
        XCTAssertEqual(pkgs[0].depends.count, 2)
        XCTAssertEqual(pkgs[0].sizeBytes, 123456)
    }

    func testProcursusCandidateIndexURLsFallback() {
        XCTAssertEqual(PackageManager.defaultDistributionPath, "dists/2000/main/binary-iphoneos-arm64/Packages.zst")
        let urls = PackageManager.candidateIndexURLs(
            baseURL: "https://apt.procurs.us",
            distributionPath: "dists/2000/main/binary-iphoneos-arm64/Packages.zst"
        )
        XCTAssertEqual(urls.map(\.lastPathComponent), ["Packages.zst", "Packages.xz", "Packages.gz", "Packages"])
    }

    @MainActor
    func testSyntheticDebInstallAndSafeUninstall() async throws {
        let tmpRoot = FileManager.default.temporaryDirectory.appendingPathComponent("xnubox-deb-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpRoot) }
        let paths = RuntimePaths(baseURL: tmpRoot)
        let vault = SigningVault(paths: paths)
        let pm = PackageManager(paths: paths, signingVault: vault)

        let controlText = "Package: demo-cli\nVersion: 1.2.3\nArchitecture: iphoneos-arm64\n"
        let controlTar = makeSimpleTar(entries: [("control", Data(controlText.utf8), 0o644)])
        let dataTar = makeSimpleTar(entries: [("usr/local/bin/hello.txt", Data("hello xnubox\n".utf8), 0o644)])
        let deb = makeSimpleAr(members: [
            ("debian-binary", Data("2.0\n".utf8)),
            ("control.tar", controlTar),
            ("data.tar", dataTar)
        ])

        let installed = try await pm.installDebData(deb, fallbackName: "fallback")
        XCTAssertEqual(installed.name, "demo-cli")
        XCTAssertEqual(installed.version, "1.2.3")
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.rootfs.appendingPathComponent("usr/local/bin/hello.txt").path))

        let removed = try pm.uninstall(name: "demo-cli")
        XCTAssertEqual(removed, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.rootfs.appendingPathComponent("usr/local/bin/hello.txt").path))
    }

    func testTarRejectsPathTraversal() {
        let evilTar = makeSimpleTar(entries: [("../../etc/passwd", Data("nope".utf8), 0o644)])
        let tmpRoot = FileManager.default.temporaryDirectory.appendingPathComponent("xnubox-tar-evil-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        XCTAssertThrowsError(try TarExtractor.extract(evilTar, to: tmpRoot)) { err in
            guard case TarError.pathTraversalDetected = err else {
                return XCTFail("Expected pathTraversalDetected, got \(err)")
            }
        }
    }

    // MARK: - Gap 2: MachOPatcher + Real MachOCodeSigner + ASN1DER

    func testMachOPatchAndRealCodeSignature() throws {
        let totalSize = 0x2000
        var bin = Data(repeating: 0, count: totalSize)

        var pz = segment_command_64()
        pz.cmd = UInt32(LC_SEGMENT_64)
        pz.cmdsize = UInt32(MemoryLayout<segment_command_64>.size)
        withUnsafeMutableBytes(of: &pz.segname) { $0.copyBytes(from: Array("__PAGEZERO".utf8)) }
        pz.vmsize = 0x1_0000_0000

        var le = segment_command_64()
        le.cmd = UInt32(LC_SEGMENT_64)
        le.cmdsize = UInt32(MemoryLayout<segment_command_64>.size)
        withUnsafeMutableBytes(of: &le.segname) { $0.copyBytes(from: Array("__LINKEDIT".utf8)) }
        le.vmaddr = 0x4000
        le.fileoff = 0x1000
        le.filesize = 0x1000
        le.vmsize = 0x4000

        var header = mach_header_64()
        header.magic = MH_MAGIC_64
        header.cputype = CPU_TYPE_ARM64
        header.cpusubtype = CPU_SUBTYPE_ARM64_ALL
        header.filetype = UInt32(MH_EXECUTE)
        header.ncmds = 2
        header.sizeofcmds = pz.cmdsize + le.cmdsize

        let hdrSize = MemoryLayout<mach_header_64>.size
        let segSize = MemoryLayout<segment_command_64>.size
        bin.withUnsafeMutableBytes { raw in
            raw.storeBytes(of: header, toByteOffset: 0, as: mach_header_64.self)
            raw.storeBytes(of: pz, toByteOffset: hdrSize, as: segment_command_64.self)
            raw.storeBytes(of: le, toByteOffset: hdrSize + segSize, as: segment_command_64.self)
        }

        let patched = try MachOPatcher.patchForDLOpen(bin)
        XCTAssertTrue(patched.report.convertedExecuteToDylib)
        XCTAssertTrue(patched.report.patchedPageZero)
        XCTAssertTrue(patched.report.injectedShimDylib)

        let entXML = Data("<plist><dict><key>get-task-allow</key><true/></dict></plist>".utf8)
        let signed = try MachOCodeSigner.signMachO(patched.data, identifier: "io.xnubox.test", entitlementsXML: entXML)
        let info = MachOCodeSigner.inspectSignature(signed)
        XCTAssertTrue(info.hasLoadCommand)
        XCTAssertEqual(info.superBlobMagic, MachOCodeSigner.csMagicEmbeddedSignature)
        XCTAssertTrue(info.hasCodeDirectory)
        XCTAssertTrue(info.hasEntitlements)
    }

    func testASN1DEREncodeDecodeRoundTrip() throws {
        let payload = ASN1DER.sequence(ASN1DER.integer(1) + ASN1DER.octetString(Data("xnubox".utf8)))
        let node = try DERNode.parse(from: payload)
        XCTAssertEqual(node.tag, 0x30)
        let kids = try node.children()
        XCTAssertEqual(kids.count, 2)
        XCTAssertEqual(kids[1].content, Data("xnubox".utf8))
    }

    // MARK: - Gap 3: WorkerFrameCodec / Partial Reads / Invalid Magic / AF_UNIX Loopback

    func testWorkerFrameCodecHandlesSplitAndCoalescedChunks() throws {
        let f1 = try WorkerFrame.encodeJSON(.heartbeat, WorkerExitPayload(pid: 1, exitCode: 0))
        let f2 = try WorkerFrame.encodeJSON(.exit, WorkerExitPayload(pid: 42, exitCode: 7, terminationSignal: 0))
        let combined = f1 + f2

        let decoder = WorkerFrameDecoder()
        let mid = combined.count / 2
        let part1 = try decoder.appendAndDecode(Data(combined.prefix(mid)))
        let part2 = try decoder.appendAndDecode(Data(combined.dropFirst(mid)))
        let all = part1 + part2

        XCTAssertEqual(all.count, 2)
        XCTAssertEqual(all[0].type, .heartbeat)
        XCTAssertEqual(all[1].type, .exit)
        XCTAssertEqual(try all[1].decodeJSON(WorkerExitPayload.self).exitCode, 7)
    }

    func testWorkerFrameCodecRejectsInvalidMagic() {
        let decoder = WorkerFrameDecoder()
        let garbage = Data([0x4E, 0x4F, 0x50, 0x45, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00])
        XCTAssertThrowsError(try decoder.appendAndDecode(garbage)) { err in
            XCTAssertEqual(err as? WorkerIPCError, .invalidMagic)
        }
    }

    func testUnixSocketChannelRoundTripAndDisconnect() throws {
        let sockPath = NSTemporaryDirectory() + "xnbx-test-\(UUID().uuidString.prefix(8)).sock"
        let server = UnixSocketChannel(label: "test.server")
        let client = UnixSocketChannel(label: "test.client")
        defer {
            client.closeAll()
            server.closeAll()
        }

        let gotFrame = expectation(description: "server received frame")
        let gotDisconnect = expectation(description: "server detected disconnect")
        server.onFrame = { frame in
            if frame.type == .heartbeat { gotFrame.fulfill() }
        }
        server.onDisconnect = { _ in gotDisconnect.fulfill() }

        try server.startListening(at: sockPath)
        try client.connect(to: sockPath)
        try client.sendJSON(.heartbeat, WorkerExitPayload(pid: 99, exitCode: 0))
        wait(for: [gotFrame], timeout: 2.0)

        client.closeAll()
        wait(for: [gotDisconnect], timeout: 2.0)
    }

    // MARK: - Gap 4: GDB RSP & RemoteXPC Codecs

    func testGDBRSPPacketEncodeDecode() {
        let pkt = GDBRSPCodec.encodeAttach(pid: 0x1A2B)
        XCTAssertEqual(String(decoding: pkt, as: UTF8.self).prefix(11), "$vAttach;1a")
        XCTAssertEqual(GDBRSPCodec.decodeReply(GDBRSPCodec.encodePacket("OK")), .ok)
        XCTAssertEqual(GDBRSPCodec.decodeReply(GDBRSPCodec.encodePacket("E08")), .errorCode("08"))
        XCTAssertEqual(GDBRSPCodec.decodeReply(Data("+".utf8)), .ack)
    }

    func testRemoteXPCFrameHeaderRoundTrip() {
        let hdr = RemoteXPCFrameHeader(flags: 0x101, bodyLength: 256, messageID: 7)
        let decoded = RemoteXPCFrameHeader.decode(from: hdr.encode())
        XCTAssertEqual(decoded, hdr)
    }

    @MainActor
    func testProcessBrokerClassifiesHeavyCommandsAsTier2() {
        let broker = ProcessBroker()
        XCTAssertEqual(broker.classifyTier(command: "java", args: ["-version"], backgrounded: false), .tier2Extension)
        XCTAssertEqual(broker.classifyTier(command: "python3", args: ["app.py"], backgrounded: false), .tier2Extension)
        XCTAssertEqual(broker.classifyTier(command: "echo", args: ["hi"], backgrounded: true), .tier2Extension)
        XCTAssertEqual(broker.classifyTier(command: "echo", args: ["hi"], backgrounded: false), .tier1Pthread)
    }

    // MARK: - Synthetic Archive Helpers

    private func makeSimpleAr(members: [(String, Data)]) -> Data {
        var out = Data("!<arch>\n".utf8)
        for (name, body) in members {
            let nameField = (name + "/").padding(toLength: 16, withPad: " ", startingAt: 0)
            let sizeField = String(body.count).padding(toLength: 10, withPad: " ", startingAt: 0)
            let header = "\(nameField)0           0     0     100644  \(sizeField)`\n"
            out.append(Data(header.utf8))
            out.append(body)
            if body.count % 2 != 0 { out.append(0x0A) }
        }
        return out
    }

    private func makeSimpleTar(entries: [(String, Data, Int)]) -> Data {
        var out = Data()
        for (path, body, mode) in entries {
            var hdr = Data(repeating: 0, count: 512)
            hdr.replaceSubrange(0..<min(100, path.utf8.count), with: Array(path.utf8.prefix(100)))
            let modeStr = String(format: "%07o", mode)
            hdr.replaceSubrange(100..<107, with: Array(modeStr.utf8))
            let sizeStr = String(format: "%011o", body.count)
            hdr.replaceSubrange(124..<135, with: Array(sizeStr.utf8))
            hdr[156] = UInt8(ascii: "0")
            hdr.replaceSubrange(257..<263, with: Array("ustar\0".utf8))
            out.append(hdr)
            out.append(body)
            let rem = body.count % 512
            if rem != 0 { out.append(Data(repeating: 0, count: 512 - rem)) }
        }
        out.append(Data(repeating: 0, count: 1024))
        return out
    }
}
