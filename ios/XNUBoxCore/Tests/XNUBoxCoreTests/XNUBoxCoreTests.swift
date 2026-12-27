import Foundation
import MachO
import XCTest
@testable import XNUBoxCore

final class XNUBoxCoreTests: XCTestCase {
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

    func testArArchiveParser() throws {
        var data = Data("!<arch>\n".utf8)
        let body = Data("2.0\n".utf8)
        let header = "debian-binary/  0           0     0     100644  4         `\n"
        XCTAssertEqual(header.utf8.count, 60)
        data.append(Data(header.utf8))
        data.append(body)

        let members = try PackageManager.parseArArchive(data)
        XCTAssertEqual(members.count, 1)
        XCTAssertEqual(members[0].name, "debian-binary")
        XCTAssertEqual(members[0].size, 4)
        XCTAssertEqual(members[0].data, body)
    }

    func testMachOPatcherConvertsExecuteToDylibAndInjectsShim() throws {
        // Минимальный валидный arm64 MH_EXECUTE с __PAGEZERO и padding до offset 0x1000.
        let totalSize = 0x1000
        var bin = Data(repeating: 0, count: totalSize)

        var seg = segment_command_64()
        seg.cmd = UInt32(LC_SEGMENT_64)
        seg.cmdsize = UInt32(MemoryLayout<segment_command_64>.size)
        withUnsafeMutableBytes(of: &seg.segname) { raw in
            let name = Array("__PAGEZERO".utf8)
            raw.copyBytes(from: name)
        }
        seg.vmsize = 0x1_0000_0000

        var header = mach_header_64()
        header.magic = MH_MAGIC_64
        header.cputype = CPU_TYPE_ARM64
        header.cpusubtype = CPU_SUBTYPE_ARM64_ALL
        header.filetype = UInt32(MH_EXECUTE)
        header.ncmds = 1
        header.sizeofcmds = seg.cmdsize

        bin.withUnsafeMutableBytes { raw in
            raw.storeBytes(of: header, toByteOffset: 0, as: mach_header_64.self)
            raw.storeBytes(of: seg, toByteOffset: MemoryLayout<mach_header_64>.size, as: segment_command_64.self)
        }

        let result = try MachOPatcher.patchForDLOpen(bin)
        XCTAssertTrue(result.report.convertedExecuteToDylib)
        XCTAssertTrue(result.report.patchedPageZero)
        XCTAssertTrue(result.report.addedRPath)
        XCTAssertTrue(result.report.injectedShimDylib)

        let outHeader = result.data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: mach_header_64.self) }
        XCTAssertEqual(outHeader.filetype, UInt32(MH_DYLIB))
        XCTAssertEqual(outHeader.ncmds, 3)
    }

    func testCodeDirectoryBlobHeader() {
        let blob = SigningVault.buildAdHocCodeDirectoryBlob(identifier: "io.xnubox.test", payload: Data(repeating: 0xAA, count: 5000))
        let magic = blob.withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self)) }
        XCTAssertEqual(magic, 0xFADE_0CC0)
    }

    @MainActor
    func testProcessBrokerClassifiesHeavyCommandsAsTier2() {
        let broker = ProcessBroker()
        XCTAssertEqual(broker.classifyTier(command: "java", args: ["-version"], backgrounded: false), .tier2Extension)
        XCTAssertEqual(broker.classifyTier(command: "python3", args: ["app.py"], backgrounded: false), .tier2Extension)
        XCTAssertEqual(broker.classifyTier(command: "ffmpeg", args: [], backgrounded: false), .tier2Extension)
        XCTAssertEqual(broker.classifyTier(command: "echo", args: ["hi"], backgrounded: true), .tier2Extension)
        XCTAssertEqual(broker.classifyTier(command: "echo", args: ["hi"], backgrounded: false), .tier1Pthread)
    }
}
