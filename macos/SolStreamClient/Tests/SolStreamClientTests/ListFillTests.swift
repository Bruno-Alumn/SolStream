import XCTest
@testable import SolStreamClient

/// What an app list asks the PC for, while an answer is still to come.
final class ListFillTests: XCTestCase {
    private var asked: [Bool] = []
    private var answers: [ListFill.Answered] = []
    private lazy var fill = ListFill { [unowned self] apps, answered in
        asked.append(apps)
        answers.append(answered)
    }

    /// However often a window comes or goes meanwhile, the windows are asked
    /// for once more, and the apps not again.
    func testOnlyOnceMoreForAllAskedMeanwhile() {
        fill(apps: true)
        for _ in 0..<5 { fill(apps: false) }
        fill(apps: true)
        XCTAssertEqual(asked, [true])
        XCTAssertTrue(answers[0](true))
        XCTAssertEqual(asked, [true, false])
        XCTAssertFalse(answers[1](false))
        XCTAssertEqual(asked, [true, false])
        fill(apps: false)
        XCTAssertEqual(asked.count, 3, "stuck after an answer")
    }

    /// Apps wanted and not come with the answer are still wanted.
    func testAppsNotGivenAreAskedForAgain() {
        fill(apps: false)
        fill(apps: true)
        fill(apps: false)
        XCTAssertTrue(answers[0](false))
        XCTAssertEqual(asked, [false, true])
        fill(apps: true)
        XCTAssertTrue(answers[1](false), "the connection went")
        XCTAssertEqual(asked, [false, true, true])
    }

    /// Answered at once, as with the connection down.
    func testAnAnswerAtOnce() {
        var count = 0
        let fill = ListFill { _, answered in count += 1; XCTAssertFalse(answered(false)) }
        fill(apps: true)
        fill(apps: false)
        XCTAssertEqual(count, 2)
    }
}
