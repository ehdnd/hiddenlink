import XCTest

final class Look: XCTestCase {
    let app = XCUIApplication(bundleIdentifier: "app.hiddenlink.phone")
    let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
    let folder = URL(fileURLWithPath: "/tmp/look")

    override func setUp() { continueAfterFailure = true }

    func shot(_ name: String) {
        try? XCUIScreen.main.screenshot().pngRepresentation.write(to: folder.appendingPathComponent(name + ".png"))
    }

    func note(_ text: String) {
        let line = "@@NOTE \(text)\n"
        if let file = try? FileHandle(forWritingTo: folder.appendingPathComponent("notes.txt")) {
            file.seekToEndOfFile(); file.write(Data(line.utf8)); try? file.close()
        }
    }

    func reveal(_ element: XCUIElement) {
        for _ in 0..<10 where !(element.exists && element.isHittable) { app.swipeUp(velocity: .slow) }
    }

    func allowSystemQuestions() {
        for _ in 0..<3 {
            let allow = springboard.buttons["Allow"]
            if allow.waitForExistence(timeout: 2) { note("시스템 질문: \(springboard.alerts.firstMatch.label)"); allow.tap() }
        }
    }

    /// 고르는 창에 보이는 사진들.
    func photos() -> [XCUIElement] {
        let grid = app.images.matching(NSPredicate(format: "identifier == 'PXGGridLayout-Info' OR label BEGINSWITH 'Photo' OR label BEGINSWITH 'Screenshot'"))
        _ = grid.firstMatch.waitForExistence(timeout: 15)
        return grid.allElementsBoundByIndex
    }

    func openPicker() {
        let button = app.buttons["사진에서 QR 코드 읽기"]
        reveal(button)
        note("버튼이 보임: \(button.exists && button.isHittable)")
        button.tap()
    }

    /// 코드가 없는 사진을 고르면 그렇다고 나오고, 같은 창을 다시 열어 QR 코드가 있는 사진을 고르면 짝을 짓는다.
    func test1Picker() {
        app.launch()
        sleep(2); shot("a1-start")
        openPicker(); sleep(3); shot("a2-picker")
        let all = photos()
        note("사진 \(all.count)장: \(all.map { "\($0.identifier)|\($0.label)" })")
        try? app.debugDescription.write(to: folder.appendingPathComponent("picker.txt"), atomically: true, encoding: .utf8)
        let failure = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'QR 코드를 찾지 못했습니다'")).firstMatch
        let paired = app.buttons["짝 지우기"]
        for index in 0..<min(all.count, 8) {
            let list = photos()
            guard index < list.count else { break }
            note("고름: \(list[index].label)")
            list[index].tap()
            sleep(3); shot("a3-chosen-\(index)")
            allowSystemQuestions()
            note("고른 뒤 - 찾지 못함: \(failure.exists), 짝을 지음: \(paired.exists), 창이 닫힘: \(photosAreGone())")
            sleep(1); shot("a4-after-\(index)")
            if paired.exists { break }
            // 같은 사진을 다시 골라도 답이 나와야 한다.
            openPicker(); sleep(3)
        }
        XCTAssertTrue(paired.waitForExistence(timeout: 5))
    }

    func photosAreGone() -> Bool {
        !app.images.matching(NSPredicate(format: "identifier == 'PXGGridLayout-Info'")).firstMatch.exists
    }

    /// 사진을 고르는 창이 열려 있을 때 링크로 열려도 물어본다.
    func test2LinkWhileChoosing() {
        app.launch(); sleep(2)
        openPicker(); sleep(3); shot("b1-picker")
        XCUIDevice.shared.system.open(URL(string: "hiddenlink://tab?k=" + String(repeating: "B", count: 85) + "A")!)
        let open = springboard.buttons["Open"]
        if open.waitForExistence(timeout: 5) { shot("b2-system"); open.tap() }
        sleep(4); shot("b3-question")
        let question = app.alerts["이 탭과 짝을 지을까요?"]
        note("고르는 창 위의 링크 - 질문: \(question.exists), 창이 닫힘: \(photosAreGone())")
        XCTAssertTrue(question.exists)
        question.buttons["취소"].tap()
    }

    /// 링크를 Safari 주소창에 넣었을 때.
    func test3Safari() {
        let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        safari.launch(); sleep(4); shot("c1-safari")
        for name in ["Continue", "Not Now", "Close"] where safari.buttons[name].exists { safari.buttons[name].tap(); sleep(1) }
        let address = safari.textFields.firstMatch.exists ? safari.textFields.firstMatch : safari.buttons["Address"]
        note("주소창: \(address.exists) \(address.identifier)|\(address.label)")
        address.tap(); sleep(1)
        for name in ["Continue", "Not Now"] where safari.buttons[name].exists { safari.buttons[name].tap(); sleep(1) }
        safari.typeText("hiddenlink://tab?k=" + String(repeating: "C", count: 85) + "A"); shot("c2-typed")
        safari.typeText("\n"); sleep(4); shot("c3-asked")
        note("Safari의 단추: \(safari.buttons.allElementsBoundByIndex.map(\.label)) 시스템의 단추: \(springboard.alerts.buttons.allElementsBoundByIndex.map(\.label))")
        for owner in [safari, springboard] where owner.buttons["Open"].exists { owner.buttons["Open"].tap(); break }
        sleep(4); shot("c4-app")
        let question = app.alerts["이 탭과 짝을 지을까요?"]
        note("Safari에서 연 링크 - 질문: \(question.exists)")
        XCTAssertTrue(question.exists)
        if question.exists { question.buttons["취소"].tap() }
    }

    /// 사진 앱에서 QR 코드를 길게 눌렀을 때.
    func test4Photos() {
        let photosApp = XCUIApplication(bundleIdentifier: "com.apple.mobileslideshow")
        photosApp.launch(); sleep(5); shot("d1-photos")
        for _ in 0..<3 {
            for name in ["Continue", "Not Now", "Allow", "OK"] where photosApp.buttons[name].exists { photosApp.buttons[name].tap(); sleep(2) }
        }
        shot("d2-photos")
        let grid = photosApp.images.matching(NSPredicate(format: "identifier == 'PXGGridLayout-Info' OR label BEGINSWITH 'Photo'"))
        note("사진 앱의 사진 \(grid.count)장: \(grid.allElementsBoundByIndex.suffix(4).map(\.label))")
        for index in [grid.count - 1, 0] where index >= 0 {
            grid.element(boundBy: index).tap(); sleep(3); shot("d3-opened-\(index)")
            // 가로로 긴 탭 화면이 세로 화면의 가운데에 놓인다. QR 코드는 그 오른쪽 절반의 가운데에 있다.
            photosApp.coordinate(withNormalizedOffset: CGVector(dx: 0.742, dy: 0.49)).press(forDuration: 1.5)
            sleep(2); shot("d4-pressed-\(index)")
            note("길게 누른 뒤의 단추: \(photosApp.buttons.allElementsBoundByIndex.map(\.label).suffix(25))")
            photosApp.terminate(); photosApp.launch(); sleep(3)
        }
    }
}
