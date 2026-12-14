import XCTest

#if DEBUG && targetEnvironment(simulator)
    final class HandwritingUITests: XCTestCase {
        @MainActor private lazy var app = XCUIApplication()

        @MainActor private func tap(_ id: String, file: StaticString = #filePath, line: UInt = #line) {
            let button = app.buttons[id].firstMatch
            XCTAssertTrue(button.waitForExistence(timeout: 8), id, file: file, line: line)
            button.tap()
        }

        @MainActor private func search(_ term: String) {
            if !app.textFields["搜索笔记本"].exists { tap("library") }
            if app.buttons["清空"].exists { tap("清空") }
            let field = app.textFields["搜索笔记本"]
            XCTAssertTrue(field.waitForExistence(timeout: 6))
            field.tap()
            field.typeText(term)
        }

        @MainActor private var hit: XCUIElement {
            app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'ink.hit.'")).firstMatch
        }

        @MainActor private func capture(_ name: String) {
            let item = XCTAttachment(screenshot: app.screenshot())
            item.name = name
            item.lifetime = .keepAlways
            add(item)
        }

        @MainActor
        func testMovedStrokesRelocateAfterRelaunch() throws {
            guard #available(iOS 27, *) else { throw XCTSkip("笔画识别定位需要 iPadOS 27") }
            continueAfterFailure = false
            XCUIDevice.shared.orientation = .portrait
            let run = UUID().uuidString
            print("Move fixture database: \(run)")
            app.launchEnvironment["ENCRE_TEST_DATABASE"] = run
            app.launchEnvironment["ENCRE_TEST_INK"] = "seed"
            app.launch()
            search("hiver")
            XCTAssertTrue(hit.waitForExistence(timeout: 25))
            let unchanged = hit.identifier
            search("ete")
            XCTAssertTrue(hit.waitForExistence(timeout: 8))
            hit.tap()
            let region = app.descendants(matching: .any)["ink.region"].firstMatch
            XCTAssertTrue(region.waitForExistence(timeout: 6))
            let old = region.frame
            app.terminate()
            app.launchEnvironment["ENCRE_TEST_INK"] = "move"
            app.launch()
            search("hiver")
            XCTAssertTrue(hit.waitForExistence(timeout: 25))
            XCTAssertEqual(hit.identifier, unchanged)
            search("ete")
            XCTAssertTrue(hit.waitForExistence(timeout: 8))
            XCTAssertEqual(
                app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'ink.hit.'")).count, 1)
            hit.tap()
            XCTAssertTrue(region.waitForExistence(timeout: 6))
            XCTAssertGreaterThan(region.frame.minY, old.maxY)
            XCTAssertGreaterThan(region.frame.minX, old.maxX)
            capture("54-moved")
            let moved = region.frame
            tap("options")
            tap("ink.reindex")
            XCTAssertTrue(region.waitForNonExistence(timeout: 5))
            search("ete")
            XCTAssertTrue(hit.waitForExistence(timeout: 25))
            hit.tap()
            XCTAssertTrue(region.waitForExistence(timeout: 6))
            XCTAssertEqual(region.frame.midY, moved.midY, accuracy: 2)
        }

        @MainActor
        func testSearchAndEditOrdinaryInkAcrossNotebooks() throws {
            continueAfterFailure = false
            XCUIDevice.shared.orientation = .portrait
            let run = UUID().uuidString
            print("Ink fixture database: \(run)")
            app.launchEnvironment["ENCRE_TEST_DATABASE"] = run
            app.launchEnvironment["ENCRE_TEST_INK"] = "seed"
            app.launch()
            XCTAssertTrue(app.buttons["current.title"].waitForExistence(timeout: 8))
            XCTAssertEqual(app.buttons["current.title"].label, "我的笔记")
            guard #available(iOS 27, *) else {
                search("Carnet")
                XCTAssertTrue(app.staticTexts["ink.unavailable"].waitForExistence(timeout: 5))
                tap("book.2")
                XCTAssertTrue(app.staticTexts["已保存到本机"].waitForExistence(timeout: 5))
                XCTAssertTrue(app.buttons["previous"].isEnabled)
                return
            }

            search("hiver")
            XCTAssertTrue(hit.waitForExistence(timeout: 25))
            XCTAssertTrue(hit.label.lowercased().contains("hiver"))
            let winter = hit.identifier
            search("ete")
            XCTAssertTrue(hit.waitForExistence(timeout: 8))
            XCTAssertTrue(hit.label.lowercased().contains("été"), hit.label)
            XCTAssertTrue(hit.label.contains("Carnet"))
            capture("50-handwriting")
            hit.tap()
            XCTAssertTrue(app.buttons["ink.clearSource"].waitForExistence(timeout: 6))
            XCTAssertEqual(app.buttons["current.title"].label, "Carnet")
            XCTAssertTrue(app.buttons["previous"].isEnabled)
            let region = app.descendants(matching: .any)["ink.region"].firstMatch
            XCTAssertTrue(region.waitForExistence(timeout: 5))
            let summer = region.frame
            XCTAssertLessThan(summer.midY, app.frame.midY)
            capture("51-summer")
            tap("橡皮")
            let base = app.coordinate(withNormalizedOffset: .zero)
            let from = base.withOffset(CGVector(dx: summer.minX, dy: summer.midY))
            let to = base.withOffset(CGVector(dx: summer.maxX, dy: summer.midY))
            from.press(forDuration: 0.08, thenDragTo: to, withVelocity: 320, thenHoldForDuration: 0.05)
            XCTAssertTrue(app.buttons["ink.clearSource"].waitForNonExistence(timeout: 6))
            XCTAssertTrue(app.staticTexts["已保存到本机"].waitForExistence(timeout: 6))
            capture("52-partial-erase")
            app.terminate()
            app.launchEnvironment["ENCRE_TEST_INK"] = nil
            app.launch()
            XCTAssertTrue(app.staticTexts["已保存到本机"].waitForExistence(timeout: 8))
            search("ete")
            XCTAssertTrue(app.staticTexts["ink.empty"].waitForExistence(timeout: 25))
            XCTAssertFalse(hit.exists)
            search("HIVER")
            XCTAssertTrue(hit.waitForExistence(timeout: 8))
            XCTAssertEqual(hit.identifier, winter)
            hit.tap()
            XCTAssertTrue(region.waitForExistence(timeout: 6))
            XCTAssertGreaterThan(region.frame.midY, summer.maxY)
            capture("53-winter")
            tap("ink.clearSource")
            XCTAssertTrue(region.waitForNonExistence(timeout: 5))
        }
    }
#endif
