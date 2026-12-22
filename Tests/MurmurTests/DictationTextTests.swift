import XCTest

final class DictationTextTests: XCTestCase {
    func testAddsASpaceOnlyWhenTheCursorFollowsAWord() {
        XCTAssertEqual(DictationText.insertion("Next one.", after: "First one."), " Next one.")
        for before in [nil, "", "Hi ", "Hi\n", "("] {
            XCTAssertEqual(DictationText.insertion("Hello.", after: before), "Hello.")
        }
    }
}
