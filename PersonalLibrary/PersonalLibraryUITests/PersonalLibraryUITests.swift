import XCTest

final class PersonalLibraryUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testWeReadSkillKeyUsesSecureInput() throws {
        let app = XCUIApplication()
        app.launch()
        app.tabBars.buttons["更多"].tap()
        // 有过同步时，此行的无障碍标签还会包含上次同步时间。
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "微信读书同步")).firstMatch.tap()
        app.buttons["Skill API"].tap()
        app.buttons["配置 API Key"].tap()
        XCTAssertTrue(app.navigationBars["配置 Skill API"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.secureTextFields["wrk-xxxxxxxx"].exists)
    }

    @MainActor
    func testSettingsReportLocalStorageForDefaultBuild() throws {
        let app = XCUIApplication()
        app.launch()
        app.tabBars.buttons["更多"].tap()
        let status = app.staticTexts["当前书库仅存储在本机"]
        for _ in 0..<3 where !status.exists { app.swipeUp() }
        XCTAssertTrue(status.exists, "设置应显示当前容器使用的实际存储位置")
        XCTAssertFalse(app.buttons["iCloud（多设备同步）"].exists, "默认构建未开启 CloudKit")
    }

    @MainActor
    func testAppLaunchesSuccessfully() throws {
        let app = XCUIApplication()
        app.launch()

        // 验证 TabBar 存在
        XCTAssertTrue(app.tabBars.buttons["藏书"].exists)
        XCTAssertTrue(app.tabBars.buttons["书架"].exists)
        XCTAssertTrue(app.tabBars.buttons["统计"].exists)
        XCTAssertTrue(app.tabBars.buttons["更多"].exists)
    }

    @MainActor
    func testBatchToolsUseSelectedEnrichmentMethod() throws {
        let app = XCUIApplication()
        app.launchArguments += ["-bookEnrichmentPreference", "traditional"]
        app.launch()
        app.tabBars.buttons["更多"].tap()
        app.buttons["数据维护"].tap()
        app.buttons["批量工具"].tap()

        let start = app.buttons["智能补全纸质书"]
        XCTAssertTrue(start.waitForExistence(timeout: 5))
        XCTAssertTrue(start.isEnabled)
        XCTAssertTrue(app.buttons["智能补全电子书"].isEnabled)
        XCTAssertFalse(app.buttons["批量 AI 智能补全"].exists)
        XCTAssertTrue(app.staticTexts.containing(
            NSPredicate(format: "label CONTAINS %@", "当前方式：传统搜索补全")
        ).firstMatch.exists)
    }

    @MainActor
    func testDuplicateISBNOpensExistingDetail() throws {
        let app = XCUIApplication()
        app.launch()
        let isbn = "978" + String(Int.random(in: 1000000000...9999999999))
        let title = "Duplicate ISBN " + isbn
        let add = app.navigationBars.buttons["plus"]
        add.tap()
        func fill(_ fieldName: String, _ value: String) {
            let field = app.textFields[fieldName]
            for _ in 0..<4 where !field.isHittable { app.swipeUp() }
            field.tap()
            field.typeText(value)
        }
        fill("ISBN", isbn)
        fill("书名", title)
        fill("作者", "Test Author")
        app.navigationBars.buttons["保存"].tap()
        XCTAssertTrue(add.waitForExistence(timeout: 10))
        add.tap()
        fill("ISBN", isbn)
        app.buttons["查询书籍信息"].tap()
        XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 10))
    }

    @MainActor
    func testAddBookFlow() throws {
        let app = XCUIApplication()
        app.launch()

        // 点击添加按钮
        app.navigationBars.buttons["plus"].tap()

        // 验证添加书籍表单出现
        XCTAssertTrue(app.navigationBars["添加新书"].exists)

        let full = app.buttons["智能补全"]
        // Form 只创建视口附近的行，向上滑动直到补全区域可见。
        let hint = app.staticTexts["先填写书名或 ISBN，即可查找缺失资料。"]
        for _ in 0..<5 where !hint.exists { app.swipeUp(velocity: .slow) }
        XCTAssertTrue(full.exists)
        XCTAssertFalse(full.isEnabled)
        XCTAssertFalse(app.buttons["AI 智能补全"].exists)
        XCTAssertTrue(hint.exists)

        let title = app.textFields["书名"]
        for _ in 0..<5 where !title.isHittable { app.swipeDown() }
        title.tap()
        title.typeText("Example")
        for _ in 0..<5 where !full.isHittable { app.swipeUp() }
        XCTAssertTrue(full.isEnabled)
    }

    /// 「数据备份」页的三个文件选择按钮都必须能真的弹出文件选择器。
    ///
    /// 回归防护：三个 `.fileImporter` 曾全部挂在同一个 `List` 上，
    /// SwiftUI 只让最后一个（导入 AI简介）生效，前两个点了没任何反应。
    @MainActor
    func testDataBackupFilePickersAllPresent() throws {
        let app = XCUIApplication()
        app.launch()

        app.tabBars.buttons["更多"].tap()
        let backupRow = app.buttons["数据备份"]
        XCTAssertTrue(backupRow.waitForExistence(timeout: 5), "找不到「数据备份」入口")
        backupRow.tap()

        for label in ["从备份恢复", "从 Excel 导入", "导入 AI简介"] {
            let button = app.buttons[label]
            XCTAssertTrue(button.waitForExistence(timeout: 5), "找不到按钮「\(label)」")
            button.tap()

            let dismiss = app.descendants(matching: .button).matching(
                NSPredicate(format: "label IN {'取消', 'Cancel'}")
            ).firstMatch
            XCTAssertTrue(
                dismiss.waitForExistence(timeout: 8),
                "点「\(label)」后文件选择器没有出现"
            )
            dismiss.tap()
            XCTAssertTrue(
                button.waitForExistence(timeout: 5),
                "关掉选择器后没能回到「数据备份」页"
            )
        }
    }
}
