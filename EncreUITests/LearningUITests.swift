import XCTest

#if DEBUG && targetEnvironment(simulator)
    final class LearningUITests: XCTestCase {
        @MainActor private lazy var app = XCUIApplication()

        @MainActor private func tap(_ id: String, file: StaticString = #filePath, line: UInt = #line) {
            let button = app.buttons[id].firstMatch
            XCTAssertTrue(button.exists || button.waitForExistence(timeout: 10), id, file: file, line: line)
            button.tap()
        }

        @MainActor private func launch(_ run: String) {
            continueAfterFailure = false
            XCUIDevice.shared.orientation = .portrait
            app.launchEnvironment["ENCRE_TEST_DATABASE"] = run
            app.launch()
            XCTAssertTrue(app.buttons["current.title"].waitForExistence(timeout: 12))
        }

        #if ENCRE_LM_UI
            /// Opt-in integration with pinned weights on the simulator host, never a default test dependency.
            @MainActor func testNaturalProseWithLocalModel() throws {
                guard #available(iOS 26, *) else { throw XCTSkip("需要 iPadOS 26 或更高版本") }
                let run = UUID().uuidString
                print("Lesson database \(run)")
                app.launchEnvironment["ENCRE_TEST_INK"] = "prose"
                app.launchEnvironment["ENCRE_TEST_LESSON"] = "qwen2.5:7b"
                launch(run)
                tap("study")
                XCTAssertTrue(app.buttons["review.reveal"].waitForExistence(timeout: 60))
                XCTAssertTrue(app.staticTexts["review.origin"].label.contains("本机模型"))
                let prompt = app.staticTexts["review.prompt"].label
                XCTAssertTrue(prompt.contains("La terre est ＿＿＿"), prompt)
                XCTAssertFalse(prompt.contains("ronde"))
                XCTAssertFalse(app.staticTexts["review.answer"].exists)
                tap("review.reveal")
                XCTAssertEqual(app.staticTexts["review.answer"].label, "ronde")
                XCTAssertTrue(app.buttons["source.1"].label.contains("La terre est ronde"))
                tap("source.1")
                XCTAssertTrue(app.descendants(matching: .any)["ink.region"].firstMatch.waitForExistence(timeout: 7))
                tap("study")
                tap("review.reveal")
                tap("grade.good")
                XCTAssertTrue(app.staticTexts["暂时没有到期卡片"].waitForExistence(timeout: 7))
                app.terminate()
                app.launchEnvironment["ENCRE_TEST_INK"] = "appendProse"
                launch(run)
                tap("study")
                XCTAssertTrue(app.buttons["review.reveal"].waitForExistence(timeout: 60))
                XCTAssertTrue(app.staticTexts["review.origin"].label.contains("本机模型"))
                let added = app.staticTexts["review.prompt"].label
                XCTAssertTrue(added.contains("Le soleil est une ＿＿＿"), added)
                XCTAssertFalse(app.staticTexts["review.answer"].exists)
                XCTAssertTrue(app.buttons["review.batches"].label.contains("当前笔记本"))
                tap("review.latest")
                XCTAssertTrue(app.buttons["review.batches"].label.contains("1 张"))
                XCTAssertEqual(app.staticTexts["review.prompt"].label, added)
                XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label == %@", prompt)).firstMatch.exists)
                app.terminate()
                app.launchEnvironment["ENCRE_TEST_INK"] = nil
                app.launchEnvironment["ENCRE_TEST_LESSON"] = nil
                launch(run)
                tap("study")
                XCTAssertTrue(app.buttons["review.reveal"].waitForExistence(timeout: 10))
                XCTAssertEqual(app.staticTexts["review.prompt"].label, added)
                tap("review.reveal")
                XCTAssertEqual(app.staticTexts["review.answer"].label, "étoile")
                XCTAssertTrue(app.buttons["source.2"].label.contains("Le soleil est une étoile"))
                tap("记录")
                XCTAssertTrue(app.staticTexts["最近 1 条复习记录"].waitForExistence(timeout: 7))
                XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", prompt)).firstMatch.exists)
            }
        #endif

        @MainActor func testNotebookSettingsAndModelConnection() {
            let run = UUID().uuidString
            launch(run)
            func capture(_ name: String) {
                let shot = XCTAttachment(screenshot: app.screenshot())
                shot.name = name
                shot.lifetime = .keepAlways
                add(shot)
            }
            tap("options")
            tap("app.settings")
            let item = app.switches["settings.eraser"].firstMatch
            XCTAssertTrue(item.waitForExistence(timeout: 5))
            XCTAssertEqual(item.value as? String, "1")
            item.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
            capture("settings-home")
            tap("settings.model")
            let key = app.secureTextFields["lesson.key"]
            XCTAssertTrue(key.waitForExistence(timeout: 5))
            capture("model-entry")
            XCTAssertFalse(app.buttons["lesson.enable"].isEnabled)
            key.tap()
            key.typeText("encre-ui-fixture-1234\n")
            tap("lesson.enable")
            XCTAssertTrue(app.buttons["lesson.try"].waitForExistence(timeout: 6))
            capture("model-linked")
            XCTAssertFalse(app.buttons["lesson.allow"].exists)
            app.terminate()
            launch(run)
            tap("options")
            tap("app.settings")
            XCTAssertTrue(item.waitForExistence(timeout: 5))
            XCTAssertEqual(item.value as? String, "0")
            tap("settings.model")
            tap("lesson.try")
            let pictures = app.switches["lesson.images"].firstMatch
            XCTAssertTrue(pictures.waitForExistence(timeout: 6))
            XCTAssertEqual(pictures.value as? String, "0")
            XCTAssertFalse(app.switches["lesson.overview"].exists)
            capture("model-permission")
            tap("lesson.local")
            XCTAssertTrue(app.buttons["lesson.settings"].waitForExistence(timeout: 6))
            XCTAssertEqual(app.buttons["lesson.settings"].label, "仅在本机")
            tap("lesson.settings")
            tap("lesson.disconnect")
            tap("移除密钥")
            XCTAssertTrue(key.waitForExistence(timeout: 6))
            app.terminate()
            launch(run)
            tap("study")
            tap("lesson.settings")
            XCTAssertTrue(key.waitForExistence(timeout: 6))
        }

        @MainActor func testSavedConsentAndRevocationOnBlankNotebook() {
            let run = UUID().uuidString
            launch(run)
            tap("options")
            tap("app.settings")
            tap("settings.model")
            let field = app.secureTextFields["lesson.key"]
            XCTAssertTrue(field.waitForExistence(timeout: 6))
            field.tap()
            field.typeText("encre-ui-fixture-1234\n")
            tap("lesson.enable")
            XCTAssertTrue(app.buttons["lesson.try"].waitForExistence(timeout: 6))
            // Relaunch before changing consent so keyboard animations cannot affect navigation.
            app.terminate()
            launch(run)
            tap("library")
            tap("shelf.settings")
            tap("settings.model")
            tap("lesson.privacy")
            tap("lesson.changeScope")
            tap("lesson.allow")
            XCTAssertTrue(app.buttons["lesson.stop"].waitForExistence(timeout: 6))
            app.terminate()
            launch(run)
            tap("study")
            let service = app.buttons["lesson.settings"]
            XCTAssertTrue(service.waitForExistence(timeout: 8))
            let connected = app.buttons.matching(
                NSPredicate(format: "identifier == 'lesson.settings' AND label == '通义千问'")).firstMatch
            XCTAssertTrue(connected.waitForExistence(timeout: 6))
            tap("lesson.settings")
            tap("lesson.privacy")
            tap("lesson.stop")
            XCTAssertTrue(app.buttons["lesson.stop"].waitForNonExistence(timeout: 5))
            app.terminate()
            launch(run)
            tap("study")
            XCTAssertTrue(service.waitForExistence(timeout: 8))
            XCTAssertEqual(service.label, "仅在本机")
            tap("lesson.settings")
            tap("lesson.disconnect")
            tap("移除密钥")
            XCTAssertTrue(field.waitForExistence(timeout: 6))
        }

        @MainActor func testModelSettingsDoNotActivateWhenSelectingAService() throws {
            guard #available(iOS 26, *) else { throw XCTSkip("需要 iPadOS 26 或更高版本") }
            launch(UUID().uuidString)
            tap("study")
            tap("lesson.settings")
            tap("lesson.service")
            tap("DeepSeek")
            XCTAssertTrue(app.buttons["lesson.enable"].waitForExistence(timeout: 5))
            XCTAssertFalse(app.buttons["lesson.enable"].isEnabled)
            XCTAssertTrue(app.secureTextFields["lesson.key"].exists)
            tap("lesson.done")
            XCTAssertEqual(app.buttons["lesson.settings"].label, "仅在本机")
            tap("study.close")
        }

        @MainActor func testCompositeStudyFromPDFAndPhoto() {
            let run = UUID().uuidString
            app.launchEnvironment["ENCRE_TEST_PDF"] = "mixed"
            app.launchEnvironment["ENCRE_TEST_MARKS"] = "0,0.28,0.399,46,31,0;1,0.28,0.399,46,31,0"
            app.launchEnvironment["ENCRE_TEST_COMPOSITE_REPLY"] = """
                {"intent":"learn","cards":[{"row":1,"focus":"Blue","answer":"蓝色","question":"Blue 的中文意思是什么？","refs":[1]}]}
                """
            launch(run)
            tap("options")
            tap("app.settings")
            tap("settings.model")
            tap("lesson.service")
            tap("DeepSeek")
            let field = app.secureTextFields["lesson.key"]
            XCTAssertTrue(field.waitForExistence(timeout: 6))
            field.tap()
            field.typeText("encre-ui-fixture-1234\n")
            tap("lesson.enable")
            XCTAssertTrue(app.buttons["lesson.try"].waitForExistence(timeout: 6))
            app.terminate()
            launch(run)
            tap("study")
            for id in ["lesson.images", "lesson.overview", "lesson.documents"] {
                let control = app.switches[id].firstMatch
                XCTAssertTrue(control.waitForExistence(timeout: 6), id)
                XCTAssertEqual(control.value as? String, "0")
                control.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.5)).tap()
            }
            tap("lesson.allow")
            let results = app.staticTexts.matching(identifier: "Blue 的中文意思是什么？")
            XCTAssertTrue(results.element(boundBy: 1).waitForExistence(timeout: 35))
            XCTAssertEqual(results.count, 2)
            app.terminate()
            app.launchEnvironment["ENCRE_TEST_COMPOSITE_REPLY"] = nil
            launch(run)
            tap("study")
            XCTAssertTrue(results.element(boundBy: 1).waitForExistence(timeout: 10))
            XCTAssertEqual(results.count, 2)
        }

        @MainActor func testPDFImportGrantIsSeparateFromNotebookAndImageAccess() throws {
            let run = UUID().uuidString
            func openPrivacy() {
                launch(run)
                tap("options")
                tap("app.settings")
                tap("settings.model")
                tap("lesson.privacy")
            }
            func flip(_ control: XCUIElement) {
                control.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.5)).tap()
            }
            launch(run)
            tap("options")
            tap("app.settings")
            tap("settings.model")
            tap("lesson.service")
            tap("DeepSeek")
            let field = app.secureTextFields["lesson.key"]
            XCTAssertTrue(field.waitForExistence(timeout: 6))
            field.tap()
            field.typeText("encre-ui-fixture-1234\n")
            tap("lesson.enable")
            XCTAssertTrue(app.buttons["lesson.try"].waitForExistence(timeout: 6))
            app.terminate()

            openPrivacy()
            let pdf = app.switches["privacy.pdf"].firstMatch
            let images = app.switches["privacy.pdfImages"].firstMatch
            XCTAssertTrue(pdf.waitForExistence(timeout: 6))
            XCTAssertEqual(pdf.value as? String, "0")
            XCTAssertFalse(images.exists)
            flip(pdf)
            XCTAssertTrue(images.waitForExistence(timeout: 5))
            XCTAssertEqual(images.value as? String, "0")
            flip(images)
            expectation(for: NSPredicate(format: "value == '1'"), evaluatedWith: images)
            waitForExpectations(timeout: 5)
            app.terminate()

            openPrivacy()
            XCTAssertTrue(images.waitForExistence(timeout: 6))
            XCTAssertEqual(pdf.value as? String, "1")
            XCTAssertEqual(images.value as? String, "1")
            XCTAssertFalse(app.buttons["lesson.stop"].exists)
            flip(pdf)
            XCTAssertTrue(images.waitForNonExistence(timeout: 5))
            app.terminate()
            openPrivacy()
            XCTAssertTrue(pdf.waitForExistence(timeout: 6))
            XCTAssertEqual(pdf.value as? String, "0")
            XCTAssertFalse(images.exists)
            flip(pdf)
            XCTAssertTrue(images.waitForExistence(timeout: 5))
            XCTAssertEqual(images.value as? String, "0")
            flip(pdf)
            XCTAssertTrue(images.waitForNonExistence(timeout: 5))
        }

        @MainActor func testBilingualMarginWithoutConnector() throws {
            guard #available(iOS 27, *) else { throw XCTSkip("需要 iPadOS 27 笔迹识别") }
            app.launchEnvironment["ENCRE_TEST_INK"] = "gap"
            launch(UUID().uuidString)
            tap("study")
            XCTAssertTrue(app.buttons["review.reveal"].waitForExistence(timeout: 30))
            XCTAssertTrue(app.staticTexts["review.prompt"].label.contains("été"))
            tap("review.reveal")
            XCTAssertEqual(app.staticTexts["review.answer"].label, "夏天")
            tap("note.1")
            XCTAssertTrue(app.descendants(matching: .any)["ink.region"].firstMatch.waitForExistence(timeout: 6))
        }

        @MainActor func testWriteConnectorOnCanvasAndReview() throws {
            guard #available(iOS 27, *) else { throw XCTSkip("需要 iPadOS 27 笔迹识别") }
            let run = UUID().uuidString
            print("Auto database \(run)")
            app.launchEnvironment["ENCRE_TEST_INK"] = "gap"
            launch(run)
            // Complete a pair with two real pen gestures on the unzoomed portrait canvas.
            let origin = app.coordinate(withNormalizedOffset: .zero)
            let scale = (app.frame.width - 32) / 1400
            let top = app.buttons["undo"].frame.midY + 40
            for y: CGFloat in [400, 430] {
                func point(_ x: CGFloat) -> XCUICoordinate {
                    origin.withOffset(CGVector(dx: 16 + x * scale, dy: top + y * scale))
                }
                point(695).press(forDuration: 0.1, thenDragTo: point(776), withVelocity: 145, thenHoldForDuration: 0.04)
            }
            XCTAssertTrue(app.buttons["undo"].isEnabled)
            tap("study")
            XCTAssertTrue(app.buttons["review.reveal"].waitForExistence(timeout: 16))
            XCTAssertTrue(app.staticTexts["review.prompt"].label.contains("été"))
            tap("review.reveal")
            XCTAssertEqual(app.staticTexts["review.answer"].label, "夏天")
            tap("grade.good")
            XCTAssertTrue(app.staticTexts["暂时没有到期卡片"].waitForExistence(timeout: 6))
        }

        @MainActor func testAutomaticReviewFromSavedInk() throws {
            guard #available(iOS 27, *) else { throw XCTSkip("需要 iPadOS 27 笔迹识别") }
            let run = UUID().uuidString
            print("Auto database \(run)")
            app.launchEnvironment["ENCRE_TEST_INK"] = "pair"
            launch(run)
            tap("study")
            XCTAssertTrue(app.buttons["review.reveal"].waitForExistence(timeout: 22), app.debugDescription)
            let prompt = app.staticTexts["review.prompt"].label
            XCTAssertTrue(prompt.contains("été"), prompt)
            XCTAssertFalse(app.staticTexts["review.answer"].exists)
            tap("review.reveal")
            XCTAssertEqual(app.staticTexts["review.answer"].label, "夏天")
            tap("source.1")
            XCTAssertTrue(app.descendants(matching: .any)["ink.region"].firstMatch.waitForExistence(timeout: 6))
            tap("study")
            tap("review.reveal")
            tap("grade.again")
            XCTAssertTrue(app.staticTexts["暂时没有到期卡片"].waitForExistence(timeout: 6))
            app.terminate()
            app.launchEnvironment["ENCRE_TEST_INK"] = nil
            launch(run)
            tap("study")
            XCTAssertTrue(app.staticTexts["暂时没有到期卡片"].waitForExistence(timeout: 6))
            tap("记录")
            XCTAssertTrue(app.staticTexts["最近 1 条复习记录"].waitForExistence(timeout: 6))
            tap("复习")
            XCTAssertTrue(app.buttons["review.reveal"].waitForExistence(timeout: 68))
            XCTAssertEqual(app.staticTexts["review.prompt"].label, prompt)
        }

        @MainActor func testOrdinaryInkEditAcceptRateAndReopen() throws {
            guard #available(iOS 27, *) else { throw XCTSkip("手写识别需要 iPadOS 27") }
            let run = UUID().uuidString
            app.launchEnvironment["ENCRE_TEST_INK"] = "seed"
            launch(run)
            tap("study")
            XCTAssertTrue(app.buttons["source.1"].waitForExistence(timeout: 25))
            XCTAssertTrue(app.buttons["source.1"].label.contains("été"))
            tap("edit.1")
            let field = app.descendants(matching: .any)["editor.question"].firstMatch
            XCTAssertTrue(field.waitForExistence(timeout: 6))
            field.tap()
            field.typeText(" Test")
            tap("editor.save")
            XCTAssertTrue(app.staticTexts["我已编辑"].waitForExistence(timeout: 6))
            tap("accept.1")
            tap("study.startReview")
            tap("review.reveal")
            tap("grade.good")
            XCTAssertTrue(app.staticTexts["暂时没有到期卡片"].waitForExistence(timeout: 6))
            app.terminate()
            app.launchEnvironment["ENCRE_TEST_INK"] = nil
            launch(run)
            tap("study")
            tap("记录")
            XCTAssertTrue(app.staticTexts["最近 1 条复习记录"].waitForExistence(timeout: 6))
            XCTAssertTrue(
                app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Test'")).firstMatch.exists)
            tap("候选题")
            tap("source.2")
            XCTAssertEqual(app.buttons["current.title"].label, "Carnet")
            XCTAssertTrue(app.buttons["previous"].isEnabled)
        }

        @MainActor func testMarkerAndUnderlineOnPreviouslyBlankScan() {
            app.launchEnvironment["ENCRE_TEST_PDF"] = "make"
            app.launchEnvironment["ENCRE_TEST_MARKS"] = "0,0.28,0.399,46,31,0"
            launch(UUID().uuidString)
            tap("study")
            tap("source.1")
            let overlay = app.descendants(matching: .any)["ink.region"].firstMatch
            XCTAssertTrue(overlay.waitForExistence(timeout: 6))
            let box = overlay.frame
            tap("next")
            XCTAssertTrue(app.staticTexts["教材已存到本机"].waitForExistence(timeout: 6))
            func line(_ y: CGFloat) {
                let p = app.coordinate(withNormalizedOffset: .zero)
                p.withOffset(CGVector(dx: box.minX + 3, dy: y)).press(
                    forDuration: 0.08,
                    thenDragTo: p.withOffset(CGVector(dx: box.maxX - 3, dy: y)), withVelocity: 98,
                    thenHoldForDuration: 0.05)
            }
            tap("荧光笔")
            line(box.midY)
            XCTAssertTrue(app.staticTexts["已保存到本机"].waitForExistence(timeout: 5))
            tap("study")
            XCTAssertTrue(app.buttons["source.2"].waitForExistence(timeout: 30))
            XCTAssertTrue(app.buttons["source.2"].label.contains("Blue"))
            tap("source.2")
            tap("钢笔")
            line(box.maxY + 1)
            XCTAssertTrue(overlay.waitForNonExistence(timeout: 5))
            tap("study")
            XCTAssertTrue(app.buttons["source.2"].waitForExistence(timeout: 12))
            XCTAssertFalse(app.buttons["source.3"].exists)
        }

        @MainActor func testRotatedCropAndLetterbox() {
            let run = UUID().uuidString
            print("Rotated database: \(run)")
            app.launchEnvironment["ENCRE_TEST_PDF"] = "rotate"
            app.launchEnvironment["ENCRE_TEST_MARKS"] = "0,0.63,0.33,34,54,0"
            launch(run)
            tap("study")
            XCTAssertTrue(app.buttons["source.1"].waitForExistence(timeout: 18))
            XCTAssertTrue(app.buttons["source.1"].label.contains("Blue"))
            tap("source.1")
            let frame = app.descendants(matching: .any)["ink.region"].firstMatch.frame
            XCTAssertEqual(frame.midX / app.frame.width, 0.63, accuracy: 0.025)
            XCTAssertGreaterThan(frame.height, frame.width)
            tap("options")
            tap("export")
            XCTAssertTrue(
                app.otherElements["ActivityListView"].waitForExistence(timeout: 8) || app.buttons["拷贝"].exists
            )
        }

        @MainActor func testTextAndScanWithCircleAndNote() throws {
            let run = UUID().uuidString
            print("PDF fixture database: \(run)")
            app.launchEnvironment["ENCRE_TEST_PDF"] = "make"
            app.launchEnvironment["ENCRE_TEST_MARKS"] = "0,0.28,0.399,46,31,0.139;1,0.28,0.399,46,31,0.139"
            launch(run)
            XCTAssertEqual(app.buttons["current.title"].label, "Field Notes")
            tap("study")
            XCTAssertTrue(app.buttons["source.1"].waitForExistence(timeout: 40))
            XCTAssertTrue(app.buttons["source.2"].waitForExistence(timeout: 40))
            for id in [1, 2] {
                let label = app.buttons["source.\(id)"].label
                XCTAssertTrue(label.contains("Blue"), label)
                XCTAssertFalse(label.contains("Green"), label)
                XCTAssertTrue(label.contains(id == 1 ? "文字层" : "扫描识别"), label)
                XCTAssertTrue(app.buttons["note.\(id)"].exists)
                if #available(iOS 27, *) { XCTAssertTrue(app.buttons["note.\(id)"].label.contains("été")) }
            }
            XCTAssertFalse(app.buttons["source.3"].exists)
            print("Model capability: " + app.staticTexts["model.status"].label)
            tap("source.2")
            let overlay = app.descendants(matching: .any)["ink.region"].firstMatch
            XCTAssertTrue(overlay.waitForExistence(timeout: 6))
            XCTAssertTrue(app.buttons["previous"].isEnabled)
            XCTAssertEqual(overlay.frame.midX / app.frame.width, 0.29, accuracy: 0.04)
            let width = overlay.frame.width
            tap("zoom")
            tap("150%")
            XCTAssertEqual(overlay.frame.width, width * 1.5, accuracy: 3)
            tap("橡皮")
            let p = app.coordinate(withNormalizedOffset: .zero)
            let x = overlay.frame.midX
            let y = overlay.frame.midY
            p.withOffset(CGVector(dx: x, dy: y - 48)).press(
                forDuration: 0.1,
                thenDragTo: p.withOffset(CGVector(dx: x, dy: y + 48)), withVelocity: 250,
                thenHoldForDuration: 0.06)
            XCTAssertTrue(overlay.waitForNonExistence(timeout: 5))
            XCTAssertTrue(app.staticTexts["已保存到本机"].waitForExistence(timeout: 6))
            tap("study")
            XCTAssertTrue(app.buttons["source.2"].waitForNonExistence(timeout: 10))
            XCTAssertTrue(app.buttons["source.1"].exists)
            tap("study.close")
            tap("undo")
            tap("study")
            XCTAssertTrue(app.buttons["source.2"].waitForExistence(timeout: 15))
            tap("study.close")
            app.terminate()
            app.launchEnvironment["ENCRE_TEST_MARKS"] = nil
            app.launchEnvironment["ENCRE_TEST_PDF"] = nil
            launch(run)
            XCTAssertEqual(app.buttons["current.title"].label, "Field Notes")
            XCTAssertTrue(app.buttons["previous"].isEnabled)
            tap("study")
            tap("source.2")
            XCTAssertTrue(overlay.waitForExistence(timeout: 6))
            XCTAssertEqual(overlay.frame.width, width, accuracy: 2)
        }
    }
#endif
