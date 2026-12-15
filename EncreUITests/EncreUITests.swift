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
            var lineY: CGFloat = 0.5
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
                var rowSum = 0
                var left = false
                var right = false
                for y in h * 45 / 100..<h * 55 / 100 {
                    for x in w / 5..<w * 4 / 5 where bytes[y * w + x] < 130 {
                        ink += 1
                        rowSum += y
                        if x < w * 4 / 10 { left = true }
                        if x > w * 6 / 10 { right = true }
                    }
                }
                if requireBothEnds && !(left && right) { return 0 }
                // The viewport centre is below the screen centre. Zooming moves the line.
                if ink > 0 { lineY = (CGFloat(rowSum) / CGFloat(ink) + 0.5) / CGFloat(h) }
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
            // Submit from the keyboard so that sheet resizing cannot move the tap target.
            title.typeText("Encre 01\n")
            let deadline = ContinuousClock.now.advanced(by: .seconds(8))
            while app.buttons["current.title"].label != "Encre 01" && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(150))
            }
            XCTAssertTrue(app.staticTexts["空白页"].waitForExistence(timeout: 5))
            XCTAssertEqual(app.buttons["current.title"].label, "Encre 01")
            // Verify creation survived relaunch and isolate PencilKit from the keyboard dismissal.
            app.terminate()
            open()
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
            tap("insert.same")
            XCTAssertTrue(app.staticTexts["空白页"].waitForExistence(timeout: 5))
            XCTAssertEqual(try inkPixels(), 0)
            XCTAssertFalse(app.buttons["undo"].isEnabled)
            tap("蓝色")
            stroke(0.28, 0.72, y: 0.34)
            saved()
            tap("paper")
            tap("横线")
            tap("paper.apply")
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
            stroke(0.43, 0.57, y: lineY)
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
            tap("options")
            tap("export")
            XCTAssertTrue(
                app.otherElements["ActivityListView"].waitForExistence(timeout: 6) || app.buttons["拷贝"].exists)
            capture("07-export")
        }

        @MainActor
        func testCancelInsertPickersKeepsNotebook() {
            continueAfterFailure = false
            XCUIDevice.shared.orientation = .portrait
            let app = XCUIApplication()
            app.launchEnvironment["ENCRE_TEST_DATABASE"] = UUID().uuidString
            app.launch()
            let add = app.buttons["addPage"]
            XCTAssertTrue(add.waitForExistence(timeout: 10))
            for picker in ["insert.pdf", "insert.photo"] {
                add.tap()
                let option = app.buttons[picker]
                XCTAssertTrue(option.waitForExistence(timeout: 4))
                option.tap()
                let cancel = app.buttons.matching(
                    NSPredicate(format: "label IN %@", ["取消", "Cancel", "关闭", "Close"])).firstMatch
                XCTAssertTrue(cancel.waitForExistence(timeout: 15), picker)
                cancel.tap()
                XCTAssertTrue(cancel.waitForNonExistence(timeout: 5))
                XCTAssertTrue(add.isEnabled)
                XCTAssertFalse(app.buttons["next"].isEnabled)
                XCTAssertFalse(app.buttons["previous"].isEnabled)
            }
        }

        @MainActor
        func testMixedPagesAndCustomInk() {
            continueAfterFailure = false
            XCUIDevice.shared.orientation = .portrait
            let app = XCUIApplication()
            app.launchEnvironment["ENCRE_TEST_DATABASE"] = UUID().uuidString
            app.launchEnvironment["ENCRE_TEST_PDF"] = "mixed"
            app.launch()
            func tap(_ id: String) {
                let button = app.buttons[id].firstMatch
                XCTAssertTrue(button.waitForExistence(timeout: 6), id)
                button.tap()
            }
            XCTAssertTrue(app.staticTexts["pdf.page"].waitForExistence(timeout: 10))
            XCTAssertEqual(app.staticTexts["pdf.page"].label, "照片")
            tap("addPage")
            XCTAssertTrue(app.buttons["insert.pdf"].exists)
            XCTAssertTrue(app.buttons["insert.photo"].exists)
            tap("insert.same")
            tap("paper")
            tap("方格")
            tap("paper.apply")
            tap("ink.colors")
            let field = app.textFields["ink.hex"]
            XCTAssertTrue(field.waitForExistence(timeout: 5))
            field.tap()
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 6) + "7B37AC")
            tap("ink.apply")
            XCTAssertTrue(app.buttons["#7B37AC"].waitForExistence(timeout: 4))
            tap("pages")
            XCTAssertEqual(app.buttons["page.3"].value as? String, "方格")
            XCTAssertEqual(app.buttons["page.2"].value as? String, "照片")
            tap("page.options.3")
            tap("前移一页")
            tap("page.1")
            XCTAssertEqual(app.staticTexts["pdf.page"].label, "PDF")
            tap("收起页面导航")
            tap("reading")
            XCTAssertFalse(app.buttons["undo"].exists)
            app.swipeUp()
            XCTAssertTrue(app.buttons["paper"].waitForExistence(timeout: 5))
            tap("reading")
            tap("focus")
            XCTAssertFalse(app.buttons["pages"].exists)
            tap("退出专注书写")
            app.terminate()
            app.launch()
            XCTAssertTrue(app.buttons["#7B37AC"].waitForExistence(timeout: 8))
            tap("pages")
            XCTAssertEqual(app.buttons["page.1"].value as? String, "PDF")
            XCTAssertEqual(app.buttons["page.2"].value as? String, "方格")
            XCTAssertEqual(app.buttons["page.3"].value as? String, "照片")
            XCTAssertEqual(app.buttons["page.4"].value as? String, "PDF")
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
