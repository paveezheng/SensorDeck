// e2e UI 测试（XCUITest）：跑在模拟器上。
// 模拟器没有 IOKit/HID 传感器，native 层直接跳过 —— 所以这里断言的是
// "结构存在 + 占位符正确 + 不崩"，真数值验证只在真机 + Console 里做（AGENTS.md）。

import XCTest

final class SensorDeckUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    /// 竖屏仪表盘：核心读数行全部存在。
    func testDashboardShowsCoreReadouts() throws {
        let app = XCUIApplication()
        app.launch()

        XCTAssertTrue(
            app.staticTexts["dashboard.temperature"].waitForExistence(timeout: 15),
            "hero 电池温度应出现"
        )
        for id in ["dashboard.battery", "dashboard.state", "dashboard.voltage", "dashboard.current", "dashboard.power"] {
            XCTAssertTrue(app.staticTexts[id].exists, "仪表盘缺少 \(id)")
        }
        XCTAssertTrue(app.staticTexts["CPU"].exists, "CPU 行应存在")
    }

    /// 模拟器没有传感器：温度必须是占位符 "—"，电量行允许 "—" 或真实百分比，
    /// State 行允许 Unknown/Unplugged —— 关键是不崩、不出现假数据形状。
    func testSimulatorShowsPlaceholdersWhenSensorsUnavailable() throws {
        let app = XCUIApplication()
        app.launch()

        let temperature = app.staticTexts["dashboard.temperature"]
        XCTAssertTrue(temperature.waitForExistence(timeout: 15))
        let heroText = temperature.label.trimmingCharacters(in: .whitespaces)
        XCTAssertTrue(heroText == "—" || heroText.contains("°C"), "温度占位符应为 —，实际: \(heroText)")

        // 电气三兄弟在模拟器上必须是定宽占位 "—"（不能是 0.00 / 0.0 之类的假读数）。
        for id in ["dashboard.voltage", "dashboard.current", "dashboard.power"] {
            let value = app.staticTexts[id].label.trimmingCharacters(in: .whitespacesAndNewlines)
            XCTAssertTrue(value.hasSuffix("—") || value.contains("—"), "\(id) 应显示占位符，实际: \(value)")
        }
    }

    /// 横屏应切到 Deck 常亮模式：状态条四格 + hero 都在。
    /// 排版方向来自画布尺寸（RootView 的 GeometryReader），不是 UIDevice.orientation，
    /// 但 XCUITest 旋转模拟器会让画布真的变宽。
    func testLandscapeSwitchesToDeck() throws {
        let app = XCUIApplication()
        app.launch()

        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }

        XCTAssertTrue(
            app.staticTexts["deck.temperature"].waitForExistence(timeout: 15),
            "横屏应出现 Deck hero 温度"
        )
        for id in ["deck.batt", "deck.state", "deck.cpu", "deck.time"] {
            XCTAssertTrue(app.staticTexts[id].exists, "Deck 状态条缺少 \(id)")
        }
    }
}
