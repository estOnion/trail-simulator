import XCTest
@testable import ControllerApp

/// IOS-44, the same rule as DEV-17.
final class NameMatchTests: XCTestCase {

    func testNormalizeUnifiesApostrophesCaseAndSpaces() {
        for raw in ["Anna’s iPhone", "Anna‘s iPhone", "Anna`s iPhone", "Anna´s iPhone",
                    "  ANNA'S   iPhone ", "anna's\tiphone\n"] {
            XCTAssertEqual(NameMatch.normalize(raw), "anna's iphone", raw)
        }
        XCTAssertEqual(NameMatch.normalize("Anna"), "anna")
    }

    func testLooseMatchReturnsTheListedName() {
        let names = ["JackL’s iPhone", "Anna’s iPhone"]
        XCTAssertEqual(NameMatch.match("anna's  iphone", in: names), "Anna’s iPhone")
        XCTAssertEqual(NameMatch.match("Anna’s iPhone", in: names), "Anna’s iPhone")
    }

    func testExactBeatsALooseTwin() {
        let names = ["Anna's iPhone", "Anna’s iPhone"]
        XCTAssertEqual(NameMatch.match("Anna’s iPhone", in: names), "Anna’s iPhone")
        XCTAssertEqual(NameMatch.match("Anna's iPhone", in: names), "Anna's iPhone")
    }

    func testAmbiguousLooseMatchMatchesNothing() {
        XCTAssertNil(NameMatch.match("ANNA'S IPHONE", in: ["Anna's iPhone", "Anna’s iPhone"]))
    }

    func testAPrefixIsNotAMatch() {
        XCTAssertNil(NameMatch.match("Anna", in: ["Anna’s iPhone"]))
    }

    func testNoNamesMatchesNothing() {
        XCTAssertNil(NameMatch.match("Anna", in: []))
    }
}
