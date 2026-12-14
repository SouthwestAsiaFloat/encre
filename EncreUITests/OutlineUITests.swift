import XCTest

#if DEBUG && targetEnvironment(simulator)
    @MainActor
    final class OutlineUITests: XCTestCase {
        private let app = XCUIApplication()

        private func launch(chooseNotebook: Bool = false) {
            continueAfterFailure = false
            XCUIDevice.shared.orientation = .portrait
            app.launch()
            if chooseNotebook {
                tap("library")
                tap("book.2")
            }
            tap("outline")
        }

        private func tap(_ id: String, file: StaticString = #filePath, line: UInt = #line) {
            let button = app.buttons[id].firstMatch
            XCTAssertTrue(button.waitForExistence(timeout: 10), id, file: file, line: line)
            button.tap()
        }

        private func hasLabel(
            _ id: String, _ text: String, file: StaticString = #filePath, line: UInt = #line
        ) {
            let item = app.descendants(matching: .any).matching(
                NSPredicate(format: "identifier == %@ AND label CONTAINS %@", id, text)
            ).firstMatch
            XCTAssertTrue(item.waitForExistence(timeout: 25), "\(id) \(text)", file: file, line: line)
        }

        private func openTextbook() {
            app.launchEnvironment["ENCRE_TEST_DATABASE"] = UUID().uuidString
            app.launchEnvironment["ENCRE_TEST_PDF"] = "outline"
            launch()
            tap("outline.full")
            tap("开始整理")
            hasLabel("outline.progress", "已收录 4 页")
            hasLabel("outline.chapter.1", "1–2")
        }

        func testCompactOutlineAndCancelCloudPreviewWithoutAKey() {
            openTextbook()
            tap("outline.compact")
            XCTAssertFalse(app.buttons["outline.page.1"].exists)
            tap("outline.expand.1")
            hasLabel("outline.page.1", "du soleil")
            tap("outline.options")
            tap("outline.deepseek")
            hasLabel("deepseek.preview.1", "du soleil")
            let send = app.buttons["deepseek.send"]
            if !send.exists { app.swipeUp() }
            XCTAssertTrue(send.waitForExistence(timeout: 4))
            XCTAssertFalse(send.isEnabled)
            tap("deepseek.cancel")
            hasLabel("outline.chapter.1", "1–2")
            tap("outline.detail.1")
            let evidence = app.buttons["outline.evidence.1"]
            if !evidence.exists || !evidence.isHittable { app.swipeUp() }
            tap("outline.evidence.1")
            XCTAssertTrue(app.buttons["ink.clearSource"].waitForExistence(timeout: 8))
        }

        func testTextbookIndexAndRelatedSource() {
            openTextbook()
            hasLabel("outline.page.1", "du soleil")
            tap("outline.detail.1")
            hasLabel("outline.related.4", "Photosynthèse")
            tap("outline.related.4")
            XCTAssertTrue(app.buttons["ink.clearSource"].waitForExistence(timeout: 8))
            XCTAssertTrue(app.buttons["previous"].isEnabled)
            XCTAssertTrue(
                app.descendants(matching: .any)["ink.region"].firstMatch.waitForExistence(timeout: 5))
            tap("outline")
            let field = app.searchFields.firstMatch
            XCTAssertTrue(field.waitForExistence(timeout: 5))
            field.tap()
            field.typeText("volcan")
            XCTAssertTrue(app.buttons["outline.page.3"].waitForExistence(timeout: 4))
            XCTAssertFalse(app.buttons["outline.page.1"].exists)
            tap("outline.page.3")
            XCTAssertTrue(app.buttons["ink.clearSource"].waitForExistence(timeout: 6))
            XCTAssertTrue(app.buttons["next"].isEnabled)
        }

        func testComparisonShowsBothQuotesAndSeparatesSearchContext() {
            openTextbook()
            tap("outline.detail.1")
            hasLabel("outline.reason.4", "共同字词")
            hasLabel("outline.from.4", "lumière")
            hasLabel("outline.related.4", "Photosynthèse")
            let from = app.buttons["outline.from.4"]
            if !from.isHittable { app.swipeUp() }
            tap("outline.from.4")
            XCTAssertTrue(app.buttons["ink.clearSource"].waitForExistence(timeout: 8))
            XCTAssertFalse(app.buttons["previous"].isEnabled)
            tap("outline")
            let field = app.searchFields.firstMatch
            XCTAssertTrue(field.waitForExistence(timeout: 5))
            field.tap()
            field.typeText("soleil")
            hasLabel("outline.page.1", "原文命中")
            hasLabel("outline.page.4", "与第 1 页相关")
            tap("outline.page.4")
            XCTAssertTrue(app.buttons["ink.clearSource"].waitForExistence(timeout: 8))
            XCTAssertFalse(app.buttons["next"].isEnabled)
        }

        func testCollapsedSectionOpensInteriorEvidence() {
            openTextbook()
            tap("outline.edit.3")
            tap("与上一节合并")
            hasLabel("outline.chapter.1", "1–3")
            tap("outline.compact")
            tap("outline.example.2")
            XCTAssertTrue(app.buttons["ink.clearSource"].waitForExistence(timeout: 8))
            XCTAssertTrue(app.buttons["previous"].isEnabled && app.buttons["next"].isEnabled)
        }

        func testChapterOverridesSurviveRestart() {
            openTextbook()
            tap("outline.edit.3")
            tap("与上一节合并")
            hasLabel("outline.chapter.1", "1–3")
            tap("outline.detail.3")
            tap("outline.split.3")
            tap("定位原文")
            tap("outline")
            hasLabel("outline.chapter.1", "1–2")
            tap("outline.edit.3")
            tap("重命名章节")
            let field = app.alerts.textFields.firstMatch
            XCTAssertTrue(field.waitForExistence(timeout: 4))
            field.tap()
            field.typeText(" ABC")
            tap("保存")
            hasLabel("outline.chapter.3", "ABC")
            app.terminate()
            app.launchEnvironment["ENCRE_TEST_PDF"] = nil
            launch()
            hasLabel("outline.chapter.3", "ABC")
            XCTAssertFalse(app.buttons["outline.full"].exists)
            tap("outline.options")
            tap("只整理有笔迹的页")
            hasLabel("outline.progress", "已收录 0 页")
            hasLabel("outline.chapter.3", "ABC")
        }

        func testHandwritingIndexOrUnavailableRecognition() {
            app.launchEnvironment["ENCRE_TEST_DATABASE"] = UUID().uuidString
            app.launchEnvironment["ENCRE_TEST_INK"] = "seed"
            launch(chooseNotebook: true)
            if #available(iOS 27, *) {
                hasLabel("outline.progress", "已收录 1 页")
                hasLabel("outline.chapter.2", "été")
                tap("outline.page.2")
                XCTAssertTrue(app.buttons["ink.clearSource"].waitForExistence(timeout: 8))
                XCTAssertTrue(app.buttons["previous"].isEnabled)
            } else {
                hasLabel("outline.chapter.2", "手写识别不可用")
                tap("outline.page.2")
                XCTAssertTrue(app.buttons["previous"].waitForExistence(timeout: 6))
            }
        }
    }
#endif
