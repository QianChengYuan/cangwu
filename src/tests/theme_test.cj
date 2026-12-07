/*
 * 苍梧单元测试：主题与颜色工具（纯逻辑，不建窗口）
 *
 * 运行：cjpm test（无需显示环境）
 */
package cangwu.tests

import std.unittest.*
import std.unittest.testmacro.*
import cangwu.ui.*

@Test
class ThemeTest {
    /* 插值端点必须精确等于两端颜色（避免 1/255 漂移被 UI 放大）。 */
    @TestCase
    func interpEndpoints(): Unit {
        let a: UInt32 = 0xFF1A2640
        let b: UInt32 = 0xFF604E40
        @Expect(lerpColor(a, b, 0.0), a)
        @Expect(lerpColor(a, b, 1.0), b)
        @Expect(lerpColor(a, b, 1.5), b)
        @Expect(lerpColor(a, b, -0.5), a)
    }

    /* 中点是逐通道平均，且 alpha 固定为 0xFF。 */
    @TestCase
    func interpMidpoint(): Unit {
        let c = lerpColor(0xFF000000, 0xFFFFFFFF, 0.5)
        @Expect((c >> 24) & 0xFF, 0xFF)
        @Expect((c >> 16) & 0xFF, 0x80)
        @Expect((c >> 8) & 0xFF, 0x80)
        @Expect(c & 0xFF, 0x80)
    }

    /* 默认主题的关键色值（改动需要在文档里同步，测试防止无意漂移）。 */
    @TestCase
    func defaults(): Unit {
        let t = Theme()
        @Expect(t.bgTop, 0xFF1A2640)
        @Expect(t.bgBottom, 0xFF604E40)
        @Expect(t.accent, 0xFF5B8DB8)
        @Expect(t.focusRing, 0xFFFFD166)
        @Expect(t.disabledText, 0xFF7C8798)
    }

    /* copy() 必须是深拷贝：两者同类型、字段可独立修改，且默认值相等。 */
    @TestCase
    func copyIsIndependent(): Unit {
        let a = Theme()
        let b = a.copy()
        @Expect(b.bgTop, a.bgTop)
        b.accent = 0xFF00FF00
        @Expect(b.accent, 0xFF00FF00)
        @Expect(a.accent, 0xFF5B8DB8)
    }
}
