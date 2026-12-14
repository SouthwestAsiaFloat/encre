import XCTest

#if DEBUG && targetEnvironment(simulator)
    final class EncreUITests: XCTestCase {
        @MainActor
        func testNotebookRoundTrip() async throws {
            continueAfterFailure = false
            let app = XCUIApplication()
            app.launchEnvironment["ENCRE_TEST_DATABASE"] = UUID().uuidString
            XCUIDevice.shared.orientation = .portrait

            func open() {
                app.launch()
                XCTAssertTrue(app.buttons["current.title"].waitForExistence(timeout: 10))
            }
            func tap(_ id: String) {
                let button = app.buttons[id].firstMatch
                XCTAssertTrue(button.exists || button.waitForExistence(timeout: 5), id)
                XCTAssertTrue(button.isEnabled, id)
                button.tap()
            }
            func stroke(_ start: CGFloat, _ end: CGFloat, y: CGFloat = 0.5) {
                func point(_ x: CGFloat) -> XCUICoordinate {
                    app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y))
                }
                point(start).press(
                    forDuration: 0.08, thenDragTo: point(end), withVelocity: 440, thenHoldForDuration: 0.05)
            }
            func saved() {
                let label = app.staticTexts["已保存到本机"]
                XCTAssertTrue(label.exists || label.waitForExistence(timeout: 5))
            }
            func capture(_ name: String) {
                let item = XCTAttachment(screenshot: app.screenshot())
                item.name = name
                item.lifetime = .keepAlways
                add(item)
            }
            // Count real ink in a band across the center, ignoring the paper pattern.
            func inkPixels(requireBothEnds: Bool = false) throws -> Int {
                let image = try XCTUnwrap(app.screenshot().image.cgImage)
                let w = image.width
                let h = image.height
                let gray = try XCTUnwrap(
                    CGContext(
                        data: nil, width: w, height: h, bitsPerComponent: 8,
                        bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
                gray.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
                let bytes = try XCTUnwrap(gray.data).assumingMemoryBound(to: UInt8.self)
                var ink = 0
                var left = false
                var right = false
                for y in h * 45 / 100..<h * 55 / 100 {
                    for x in w / 5..<w * 4 / 5 where bytes[y * w + x] < 130 {
                        ink += 1
                        if x < w * 4 / 10 { left = true }
                        if x > w * 6 / 10 { right = true }
                    }
                }
                if requireBothEnds && !(left && right) { return 0 }
                return ink
            }
            // PencilKit presents a restored stroke in tiles. Both ends of this test line survive
            // the central erase. A single visible tile cannot establish the final pixel count.
            func restoredInk() async throws -> Int {
                let deadline = ContinuousClock.now.advanced(by: .seconds(4))
                var pixels = 0
                while ContinuousClock.now < deadline {
                    let next = try inkPixels(requireBothEnds: true)
                    if next > 0 && next == pixels { return next }
                    pixels = next
                    try await Task.sleep(for: .milliseconds(150))
                }
                XCTFail("The restored stroke did not settle with both ends visible.")
                return pixels
            }
            open()
            tap("library")
            tap("book.new")
            let title = app.textFields["book.title"]
            XCTAssertTrue(title.waitForExistence(timeout: 5))
            title.tap()
            title.typeText("Encre 01")
            tap("book.confirm")
            XCTAssertTrue(app.staticTexts["空白页"].waitForExistence(timeout: 5))
            XCTAssertEqual(app.buttons["current.title"].label, "Encre 01")
            stroke(0.30, 0.70)
            saved()
            XCTAssertGreaterThan(try inkPixels(), 200)
            tap("undo")
            XCTAssertEqual(try inkPixels(), 0)
            tap("redo")
            let redone = try await restoredInk()
            XCTAssertGreaterThan(redone, 200)
            capture("01-first-page")
            tap("addPage")
            XCTAssertTrue(app.staticTexts["空白页"].waitForExistence(timeout: 5))
            XCTAssertEqual(try inkPixels(), 0)
            XCTAssertFalse(app.buttons["undo"].isEnabled)
            tap("蓝色")
            stroke(0.28, 0.72, y: 0.34)
            saved()
            tap("paper")
            tap("横线")
            capture("02-second-page")
            app.terminate()
            open()
            saved()
            XCTAssertEqual(app.buttons["current.title"].label, "Encre 01")
            XCTAssertTrue(app.buttons["previous"].isEnabled)
            XCTAssertEqual(try inkPixels(), 0)
            tap("previous")
            saved()
            let full = try await restoredInk()
            XCTAssertGreaterThan(full, 200)
            tap("zoom")
            tap("150%")
            XCTAssertGreaterThan(try inkPixels(), full)
            capture("03-zoom")
            tap("橡皮")
            stroke(0.43, 0.57)
            saved()
            capture("04-erased")
            app.terminate()
            open()
            saved()
            let remaining = try await restoredInk()
            capture("05-reopened")
            XCTAssertGreaterThan(remaining, 100)
            XCTAssertLessThan(remaining, full)
            tap("library")
            capture("06-books")
            tap("book.1")
            XCTAssertTrue(app.staticTexts["空白页"].waitForExistence(timeout: 5))
            tap("library")
            tap("book.2")
            saved()
            let switchedBack = try await restoredInk()
            XCTAssertEqual(switchedBack, remaining)
            tap("export")
            XCTAssertTrue(
                app.otherElements["ActivityListView"].waitForExistence(timeout: 6) || app.buttons["拷贝"].exists)
            capture("07-export")
        }

        @MainActor
        func testRenameArchiveAndRestore() {
            continueAfterFailure = false
            XCUIDevice.shared.orientation = .portrait
            let app = XCUIApplication()
            app.launchEnvironment["ENCRE_TEST_DATABASE"] = UUID().uuidString
            app.launch()
            func tap(_ id: String) {
                let button = app.buttons[id].firstMatch
                XCTAssertTrue(button.exists || button.waitForExistence(timeout: 6), id)
                button.tap()
            }
            tap("current.title")
            let field = app.textFields["book.title"]
            XCTAssertTrue(field.waitForExistence(timeout: 5))
            field.tap()
            field.typeText(" 2026")
            tap("book.confirm")
            let name = app.buttons["current.title"].label
            XCTAssertTrue(name.contains("2026"))
            tap("options")
            tap("归档笔记本")
            XCTAssertTrue(app.buttons["重新加载"].waitForExistence(timeout: 5))
            tap("library")
            tap("book.archives")
            tap("book.1")
            XCTAssertTrue(app.buttons["current.title"].waitForExistence(timeout: 5))
            XCTAssertEqual(app.buttons["current.title"].label, name)
            // Rotate with the drawer open. Wait for the docked controls before testing a fresh tap.
            tap("library")
            XCTAssertTrue(app.buttons["book.new"].waitForExistence(timeout: 5))
            XCUIDevice.shared.orientation = .landscapeLeft
            defer { XCUIDevice.shared.orientation = .portrait }
            XCTAssertTrue(app.buttons["library"].waitForNonExistence(timeout: 5))
            XCTAssertGreaterThan(app.frame.width, app.frame.height)
            tap("关闭侧栏")
            tap("library")
            XCTAssertTrue(app.buttons["book.new"].waitForExistence(timeout: 6))
            let search = app.textFields["搜索笔记本"]
            search.tap()
            search.typeText("XYZ")
            XCTAssertTrue(app.staticTexts["没有匹配的笔记本"].waitForExistence(timeout: 4))
            tap("清空")
            XCTAssertTrue(app.buttons["book.1"].waitForExistence(timeout: 4))
            XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 4))
            let item = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            item.name = "08-landscape"
            item.lifetime = .keepAlways
            add(item)
        }
    }
#endif
