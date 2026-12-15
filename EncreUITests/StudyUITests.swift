import XCTest

#if DEBUG && targetEnvironment(simulator)
    final class StudyUITests: XCTestCase {
        @MainActor private lazy var app = XCUIApplication()
        @MainActor private var status: XCUIElement { app.staticTexts["study.status"] }

        @MainActor private func launch() {
            continueAfterFailure = false
            XCUIDevice.shared.orientation = .portrait
            let run = UUID().uuidString
            print("Study fixture database: \(run)")
            app.launchEnvironment["ENCRE_TEST_DATABASE"] = run
            app.launch()
        }

        @MainActor private func tap(_ id: String, file: StaticString = #filePath, line: UInt = #line) {
            let button = app.buttons[id].firstMatch
            XCTAssertTrue(button.exists || button.waitForExistence(timeout: 8), id, file: file, line: line)
            XCTAssertTrue(button.isEnabled, id, file: file, line: line)
            button.tap()
        }

        @MainActor private func capture(_ name: String) {
            let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            shot.name = name
            shot.lifetime = .keepAlways
            add(shot)
        }

        @MainActor private func waitFor(
            _ caption: String, after revision: String = "",
            file: StaticString = #filePath, line: UInt = #line
        ) {
            let condition = NSPredicate(format: "label == %@ AND value != %@", caption, revision)
            let expectation = XCTNSPredicateExpectation(predicate: condition, object: status)
            XCTAssertEqual(
                XCTWaiter.wait(for: [expectation], timeout: 10), .completed, caption, file: file, line: line)
        }

        @MainActor private func stroke(y: CGFloat, from: CGFloat = 0.21, to: CGFloat = 0.76) {
            func point(_ x: CGFloat) -> XCUICoordinate {
                app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y))
            }
            point(from).press(
                forDuration: 0.08, thenDragTo: point(to), withVelocity: 460, thenHoldForDuration: 0.05)
        }

        @MainActor
        func testStudyFromEditableSampleToReviewAndRelaunch() throws {
            launch()
            tap("study")
            XCTAssertTrue(app.buttons["study.create"].waitForExistence(timeout: 5))
            capture("30-start")
            tap("study.create")
            waitFor("2 道候选题")
            capture("31-sample")
            tap("study.openSample")
            XCTAssertTrue(app.buttons["accept.1"].waitForExistence(timeout: 6))
            capture("32-suggestions")
            tap("source.1")
            waitFor("已标出题目来源")
            capture("33-source")
            tap("study.clearSource")
            tap("study.openSample")
            tap("dismiss.2")
            tap("accept.1")
            tap("study.startReview")
            XCTAssertTrue(app.buttons["review.reveal"].waitForExistence(timeout: 5))
            XCTAssertFalse(app.buttons["source.1"].exists)
            capture("34-recall")
            tap("review.reveal")
            XCTAssertTrue(app.buttons["grade.good"].waitForExistence(timeout: 4))
            capture("35-answer")
            tap("grade.good")
            XCTAssertTrue(app.staticTexts["暂时没有到期卡片"].waitForExistence(timeout: 4))
            tap("记录")
            XCTAssertTrue(app.staticTexts["最近 1 条复习记录"].waitForExistence(timeout: 5))
            capture("36-history")
            app.terminate()
            app.launch()
            waitFor("已匹配 2 行")
            tap("study")
            tap("记录")
            XCTAssertTrue(app.staticTexts["最近 1 条复习记录"].waitForExistence(timeout: 4))
            tap("候选题")
            XCTAssertFalse(app.buttons["accept.1"].exists)
            XCTAssertFalse(app.buttons["accept.2"].exists)
            tap("study.close")
        }

        @MainActor
        func testSampleEditsOutsideAndInsideSource() throws {
            launch()
            tap("study")
            tap("study.create")
            waitFor("2 道候选题")
            let firstRevision = try XCTUnwrap(status.value as? String)
            stroke(y: 0.72)
            waitFor("2 道候选题", after: firstRevision)
            let outsideRevision = try XCTUnwrap(status.value as? String)
            capture("40-outside")
            tap("study")
            tap("accept.1")
            tap("study.close")
            tap("橡皮")
            stroke(y: 0.365)
            waitFor("1 道候选题", after: outsideRevision)
            let erasedRevision = try XCTUnwrap(status.value as? String)
            capture("41-erased")
            tap("study")
            XCTAssertTrue(app.buttons["accept.2"].waitForExistence(timeout: 4))
            tap("复习")
            XCTAssertTrue(app.buttons["keep.1"].waitForExistence(timeout: 4))
            XCTAssertFalse(app.buttons["review.reveal"].exists)
            capture("42-changed")
            tap("keep.1")
            XCTAssertTrue(app.buttons["review.reveal"].waitForExistence(timeout: 4))
            tap("study.close")
            tap("undo")
            waitFor("1 道候选题", after: erasedRevision)
            tap("橡皮")
            stroke(y: 0.523)
            waitFor("已匹配 1 行")
            app.terminate()
            app.launch()
            waitFor("已匹配 1 行")
            tap("study")
            XCTAssertTrue(app.buttons["study.startReview"].waitForExistence(timeout: 4))
            XCTAssertFalse(app.buttons["accept.2"].exists)
            tap("复习")
            XCTAssertTrue(app.buttons["review.reveal"].waitForExistence(timeout: 4))
            tap("review.reveal")
            tap("source.1")
            waitFor("已标出题目来源")
            capture("43-restored")
        }

        @MainActor
        func testJumpFromOtherNotebookAndEraseAfterZoom() {
            launch()
            tap("study")
            tap("study.create")
            waitFor("2 道候选题")
            tap("addPage")
            tap("insert.same")
            XCTAssertTrue(app.staticTexts["空白页"].waitForExistence(timeout: 4))
            XCTAssertFalse(app.staticTexts["study.status"].exists)
            tap("library")
            tap("book.1")
            XCTAssertEqual(app.buttons["current.title"].label, "我的笔记")
            tap("study")
            tap("source.2")
            waitFor("已标出题目来源")
            XCTAssertEqual(app.buttons["current.title"].label, "四季 · 手写示例")
            XCTAssertTrue(app.buttons["next"].isEnabled)
            tap("zoom")
            tap("150%")
            capture("44-zoom-source")
            tap("橡皮")
            stroke(y: 0.514, from: 0.14, to: 0.88)
            waitFor("1 道候选题")
            capture("45-zoom-edited")
            tap("study")
            XCTAssertTrue(app.buttons["accept.1"].waitForExistence(timeout: 4))
            XCTAssertFalse(app.buttons["accept.2"].exists)
            tap("dismiss.1")
            tap("已忽略 · 1")
            tap("restore.1")
            XCTAssertTrue(app.buttons["accept.1"].waitForExistence(timeout: 5))
            tap("study.close")
            tap("undo")
            waitFor("2 道候选题")
            capture("46-undo")
        }
    }
#endif
