import XCTest
import CluecoseCore
import LibreCRKit
@testable import Cluecose

/// The NFC receiver-ID ladder that decides which identity a sensor scan
/// presents, and the two Abbott account-ID folds behind it.
///
/// Order matters for the user-visible contract: OUR OWN ID must come first so
/// a scan of a sensor we already paired takes the very first tap (keep
/// working, change nothing); the other-app folds and the raw
/// other-Cluecose-install ID are the takeover fallbacks.
final class ReceiverCandidateTests: XCTestCase {

    private let sampleAccount = "2977dec2-492a-11ea-9702-0242ac110002"

    // MARK: Golden fold vectors (LibreCRKit protocol.md — DiaBLE sample account)

    func testFreeStyleLibre3FoldMatchesProtocolVector() {
        XCTAssertEqual(Libre3ReceiverID(accountID: sampleAccount, derivation: .freeStyleLibre3).value, 0x1f416d8d)
        XCTAssertEqual(Libre3ReceiverID(accountID: sampleAccount, derivation: .freeStyleLibre3).littleEndianHex, "8d6d411f")
    }

    func testLibreByAbbottFoldMatchesProtocolVector() {
        XCTAssertEqual(Libre3ReceiverID(accountID: sampleAccount, derivation: .libreByAbbott).value, 0x8356f9c7)
        XCTAssertEqual(Libre3ReceiverID(accountID: sampleAccount, derivation: .libreByAbbott).littleEndianHex, "c7f95683")
    }

    // MARK: Ladder order

    @MainActor
    func testOwnAccountlessIDIsFirstCandidate() {
        let candidates = LibreDirectReader.receiverIDCandidates(accountID: nil)
        XCTAssertFalse(candidates.isEmpty)
        XCTAssertEqual(candidates.first?.value, LibreDirectReader.accountlessReceiverID())
        XCTAssertEqual(candidates.first?.source, "accountless")
    }

    @MainActor
    func testAccountIDAppendsAbbottFoldsAfterOwnID() {
        let candidates = LibreDirectReader.receiverIDCandidates(accountID: sampleAccount)
        // Own ID first, then the two Abbott folds of the account UUID.
        XCTAssertEqual(candidates[0].source, "accountless")
        XCTAssertEqual(candidates[1].value, 0x1f416d8d)
        XCTAssertEqual(candidates[1].source, "freeStyleLibre3")
        XCTAssertEqual(candidates[2].value, 0x8356f9c7)
        XCTAssertEqual(candidates[2].source, "libreByAbbott")
        // The raw-hex parse of a UUID is not 8 hex digits → no extra candidate.
        XCTAssertEqual(candidates.count, 3)
    }

    @MainActor
    func testRawReceiverHexFromOtherInstallIsLastCandidate() {
        // The 8-hex-digit case: another Cluecose install's "Your receiver ID".
        // It must come AFTER the Abbott folds (the Libre-app case is the
        // common one; the Cluecose-cross-install case is exact and last).
        let candidates = LibreDirectReader.receiverIDCandidates(accountID: "d82eec8f")
        XCTAssertEqual(candidates.first?.source, "accountless")
        XCTAssertEqual(candidates.last?.value, 0x8fec2ed8) // LE parse of "d82eec8f"
        XCTAssertEqual(candidates.last?.source, "otherInstall")
        XCTAssertEqual(candidates.count, 2)
    }

    @MainActor
    func testWhitespaceIsTrimmedFromTheField() {
        let candidates = LibreDirectReader.receiverIDCandidates(accountID: "  d82eec8f \n")
        XCTAssertEqual(candidates.last?.source, "otherInstall")
    }

    @MainActor
    func testOwnIDDedupesWhenTheFoldsCollideWithIt() {
        // Whatever the stored accountless ID happens to be, the ladder must
        // never contain it twice.
        let candidates = LibreDirectReader.receiverIDCandidates(accountID: sampleAccount)
        let values = candidates.map(\.value)
        XCTAssertEqual(values.count, Set(values).count)
        let own = LibreDirectReader.accountlessReceiverID()
        XCTAssertEqual(values.filter { $0 == own }.count, 1)
    }
}
