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

    /// 고르는 창에 보이는 사진들. 새것부터 나온다.
    var grid: XCUIElementQuery { app.images.matching(NSPredicate(format: "identifier == 'PXGGridLayout-Info'")) }
    var photosAreGone: Bool { !grid.firstMatch.exists }

    func openPicker() {
        let button = app.buttons["사진에서 QR 코드 읽기"]
        reveal(button)
        note("버튼이 보임: \(button.exists && button.isHittable)")
        button.tap()
        note("사진이 나옴: \(grid.firstMatch.waitForExistence(timeout: 40)), \(grid.count)장")
        sleep(3)
    }

    func choose(_ index: Int, _ name: String) {
        let photo = grid.element(boundBy: index)
        note("고름 \(name): \(photo.label)")
        photo.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        for _ in 0..<20 where !photosAreGone { usleep(500_000) }
        sleep(3); shot("a-\(name)")
    }

    var failure: XCUIElement { app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'QR 코드를 찾지 못했습니다'")).firstMatch }
    var unpair: XCUIElement { app.buttons["짝 지우기"].firstMatch }

    /// 코드가 없는 사진을 고르면 그렇다고 나오고, QR 코드가 있는 사진을 고르면 짝을 짓는다. 짝을 지우고 같은 사진을 또 골라도 짝을 짓는다.
    func test1Picker() {
        app.launch(); sleep(2)
        openPicker(); shot("a-picker"); choose(1, "plain")
        note("코드가 없는 사진 - 찾지 못함: \(failure.waitForExistence(timeout: 10)), 짝을 지음: \(unpair.exists), 창이 닫힘: \(photosAreGone)")
        XCTAssertTrue(failure.exists)
        for turn in ["first", "again"] {
            openPicker(); choose(0, turn)
            allowSystemQuestions()
            note("QR 코드가 있는 사진(\(turn)) - 짝을 지음: \(unpair.waitForExistence(timeout: 10)), 찾지 못함: \(failure.exists), 창이 닫힘: \(photosAreGone)")
            XCTAssertTrue(unpair.exists)
            shot("a-paired-\(turn)")
            guard turn == "first", unpair.exists else { break }
            reveal(unpair); unpair.tap(); sleep(2); shot("a-unpair")
            app.buttons.matching(NSPredicate(format: "label == '짝 지우기'")).allElementsBoundByIndex.last?.tap()
            sleep(2); note("짝을 지움: \(!unpair.exists)")
            app.swipeDown(); app.swipeDown()
        }
    }

    /// 사진을 고르는 창이 열려 있을 때 링크로 열려도 물어본다.
    func test2LinkWhileChoosing() {
        app.launch(); sleep(2)
        openPicker(); shot("b1-picker")
        XCUIDevice.shared.system.open(URL(string: "hiddenlink://tab?k=" + String(repeating: "B", count: 85) + "A")!)
        let open = springboard.buttons["Open"]
        if open.waitForExistence(timeout: 5) { shot("b2-system"); open.tap() }
        sleep(4); shot("b3-question")
        let question = app.alerts["이 탭과 짝을 지을까요?"]
        note("고르는 창 위의 링크 - 질문: \(question.exists), 창이 닫힘: \(photosAreGone)")
        XCTAssertTrue(question.exists)
        question.buttons["취소"].tap()
    }

    /// 처음 나오는 안내를 넘긴다.
    func skipWelcome(_ other: XCUIApplication) {
        for _ in 0..<4 {
            for name in ["Continue", "Not Now", "Close", "Allow", "OK", "Done", "Skip"] where other.buttons[name].exists && other.buttons[name].isHittable {
                note("넘김: \(name)"); other.buttons[name].tap(); sleep(2)
            }
        }
    }

    func dump(_ other: XCUIApplication, _ name: String) {
        try? other.debugDescription.write(to: folder.appendingPathComponent(name + ".txt"), atomically: true, encoding: .utf8)
    }

    /// 링크를 Safari 주소창에 넣었을 때.
    func test3Safari() {
        let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        safari.activate(); _ = safari.wait(for: .runningForeground, timeout: 60); sleep(5); shot("c1-safari")
        skipWelcome(safari); dump(safari, "safari")
        let address = [safari.textFields["TabBarItemTitle"], safari.textFields["Address"], safari.buttons["Address"], safari.textFields.firstMatch]
            .first { $0.exists }
        note("주소창: \(address?.identifier ?? "없음")|\(address?.label ?? "")")
        address?.tap(); sleep(2); skipWelcome(safari)
        safari.typeText("hiddenlink://tab?k=" + String(repeating: "C", count: 85) + "A"); sleep(1); shot("c2-typed")
        safari.typeText("\n"); sleep(5); shot("c3-asked"); dump(safari, "safari-asked")
        note("Safari의 단추: \(safari.buttons.allElementsBoundByIndex.map(\.label)) 시스템의 단추: \(springboard.alerts.buttons.allElementsBoundByIndex.map(\.label))")
        for owner in [safari, springboard] where owner.buttons["Open"].exists { owner.buttons["Open"].tap(); break }
        let question = app.alerts["이 탭과 짝을 지을까요?"]
        note("Safari에서 연 링크 - 질문: \(question.waitForExistence(timeout: 15))")
        shot("c4-app"); XCTAssertTrue(question.exists)
        if question.exists { question.buttons["취소"].tap() }
    }

    /// 사진 앱에서 QR 코드를 길게 눌렀을 때.
    func test4Photos() {
        let other = XCUIApplication(bundleIdentifier: "com.apple.mobileslideshow")
        other.activate(); _ = other.wait(for: .runningForeground, timeout: 60); sleep(5); shot("d1-photos")
        skipWelcome(other); shot("d2-photos"); dump(other, "photos")
        let all = other.images.matching(NSPredicate(format: "identifier == 'PXGGridLayout-Info'"))
        note("사진 앱의 사진 \(all.count)장: \(all.allElementsBoundByIndex.map(\.label))")
        // 새것이 맨 뒤에 있다.
        let newest = all.allElementsBoundByIndex.last { $0.label.contains("December") }
        newest?.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap(); sleep(4); shot("d3-opened")
        // 가로로 긴 탭 화면이 세로 화면의 가운데에 놓인다. QR 코드는 그 오른쪽 절반의 가운데에 있다.
        other.coordinate(withNormalizedOffset: CGVector(dx: 0.742, dy: 0.49)).press(forDuration: 1.5)
        sleep(3); shot("d4-pressed"); dump(other, "photos-pressed")
        note("길게 누른 뒤의 단추: \(other.buttons.allElementsBoundByIndex.map(\.label).suffix(25))")
    }
}
