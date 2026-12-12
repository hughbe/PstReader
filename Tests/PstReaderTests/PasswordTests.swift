//
//  PasswordTests.swift
//
//
//  Created by Hugh Bellamy on 12/12/2026.
//

import Foundation
@testable import PstReader
import XCTest

/// [MS-PST] 2.4.3.3 PST Password Security.
final class PasswordTests: XCTestCase {
    /// Every password-protected test file whose password is known, mostly from its file name.
    private static let knownPasswords: [(file: String, password: String)] = [
        ("2003_no-encryption_quickquick", "quickquick"),
        ("2003_high-encryption_quickquick", "quickquick"),
        ("2003_high-encryption_quickquick 2", "quickquick"),
        ("2003_compressable-encryption_quickquick", "quickquick"),
        ("2003_no-encryption_quickquick12", "quickquick12"),
        ("2003_compressable-encryption_quickbrownfox", "quickbrownfox"),
        ("2003_high-encryption_quickbrownfox3", "quickbrownfox3"),
        ("2003_outlook-high-encryption_cheechNchong", "cheechNchong"),
        ("97_outlook_qwerty12345", "qwerty12345"),
        ("97_outlook_pass12345", "pass12345"),
        ("2007_default_a1sellers", "a1sellers"),
        ("2007_default_orxgnm", "orxgnm"),
        ("openwall", "openwall"),
        ("password", "password"),
        ("test_ansi", "test"),
        ("test_unicode", "test"),
    ]

    func testProtectedFilesNeedTheirPassword() throws {
        for (file, password) in PasswordTests.knownPasswords {
            let data = try getData(name: file)

            XCTAssertThrowsError(try PstFile(data: data), file) { error in
                guard case PstReadError.passwordRequired = error else {
                    return XCTFail("\(file): \(error)")
                }
            }
            for wrong in ["", "wrong", password.uppercased(), password + " "] where wrong != password {
                XCTAssertThrowsError(try PstFile(data: data, password: wrong), "\(file): \(wrong)") { error in
                    guard case PstReadError.incorrectPassword = error else {
                        return XCTFail("\(file): \(error)")
                    }
                }
            }

            let pst = try PstFile(data: data, password: password)
            XCTAssertTrue(pst.isPasswordProtected, file)
            XCTAssertTrue(pst.isPassword(password), file)
            XCTAssertFalse(pst.isPassword("wrong"), file)
            XCTAssertNotNil(try pst.getRootFolder(), file)
        }
    }

    func testIgnoringProtection() throws {
        for file in ["passworded", "passwordprotectedPST", "Outlook_enc", "2k_outlook_qwerty1234", "user1@test.lab", "2003_no-encryption_quickquick"] {
            let data = try getData(name: file)
            XCTAssertThrowsError(try PstFile(data: data), file)

            let pst = try PstFile(data: data, password: .ignoreProtection)
            XCTAssertTrue(pst.isPasswordProtected, file)
            XCTAssertFalse(pst.isPassword("wrong"), file)
            XCTAssertNotNil(try pst.getRootFolder(), file)
        }
    }

    func testFilesWithoutPasswordOpen() throws {
        for file in ["Outlook98Backup.pst", "DFRWS2009-Outlook-Email", "submessage"] {
            let data = try getData(name: file)
            for pst in [try PstFile(data: data), try PstFile(data: data, password: "anything"), try PstFile(data: data, password: .ignoreProtection)] {
                XCTAssertFalse(pst.isPasswordProtected, file)
                XCTAssertTrue(pst.isPassword("anything"), file)
            }
        }
    }

    /// The test files' OSTs store 0xFFFFFFFF as their password CRC, but Outlook opens OSTs without one.
    func testOstsAreNotPasswordProtected() throws {
        for file in ["pstreadertests@outlook.com.ost", "example-2013.ost"] {
            let pst = try PstFile(data: try getData(name: file))
            XCTAssertEqual(0xFFFFFFFF, pst.messageStore?.pstPassword, file)
            XCTAssertFalse(pst.isPasswordProtected, file)
        }
    }

    /// [MS-PST] 5.3: seed zero and no final XOR, unlike zlib's CRC-32 (0xCBF43926 for this input).
    func testCRC() {
        XCTAssertEqual(0, CRC32.compute([UInt8]()))
        XCTAssertEqual(0x2DFD2D88, CRC32.compute(Array("123456789".utf8)))
        XCTAssertEqual(4287861639, CRC32.compute(Array("quickquick".utf8)))
    }

    /// No test file has a non-ASCII password, so both encodings Outlook could have used are accepted.
    func testNonAsciiPasswordCRCs() {
        XCTAssertEqual([0x5E8FB5A8, 0x8AF76F07], PstFile.passwordCRCs("café"))
        XCTAssertEqual(Set(PstFile.passwordCRCs("quickquick")), [4287861639])
        XCTAssertEqual(1, PstFile.passwordCRCs("日本").count)
    }
}
