/*
 * 苍梧单元测试：布局树（column / row 的 padding 与 gap、measure）
 *
 * 全部用 spacer 作子项：spacer 的 measure 是 (0, h)，不触发文字度量，
 * 因此在没有窗口/显示环境的机器上也能跑。
 */
package cangwu.tests

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import cangwu.core.*

@Test
class LayoutTest {
    /* column：padding 内缩、gap 间隔、叶子顺序与坐标。 */
    @TestCase
    func columnPaddingAndGap(): Unit {
        let el = column([spacer(10.0), spacer(20.0), spacer(30.0)], gap: 8.0, padding: 16.0)
        let out = ArrayList<LayoutNode>()
        layoutTree(el, 100, 50, 400.0, out)
        @Expect(out.size, 3)
        @Expect(out[0].x, 116)
        @Expect(out[0].y, 66)
        /* 第二个：16 + 10 + 8 = 34，相对 y 起点 */
        @Expect(out[1].y, 84)
        /* 第三个：16 + 10 + 8 + 20 + 8 = 62 */
        @Expect(out[2].y, 112)
    }

    /* row：padding 内缩、gap 间隔；宽度为 0 的 spacer 依次平铺。 */
    @TestCase
    func rowPaddingAndGap(): Unit {
        let el = row([spacer(10.0), spacer(10.0), spacer(10.0)], gap: 6.0, padding: 4.0)
        let out = ArrayList<LayoutNode>()
        layoutTree(el, 0, 0, 400.0, out)
        @Expect(out.size, 3)
        @Expect(out[0].x, 4)
        @Expect(out[1].x, 10)
        @Expect(out[2].x, 16)
    }

    /* 嵌套：column 里放一个带 padding 的 row，row 的子项要按双层面板内缩。 */
    @TestCase
    func nestedPadding(): Unit {
        let el = column([row([spacer(10.0), spacer(10.0)], gap: 2.0, padding: 10.0)], gap: 4.0, padding: 20.0)
        let out = ArrayList<LayoutNode>()
        layoutTree(el, 0, 0, 400.0, out)
        @Expect(out.size, 2)
        /* 外层 padding 20，row 内层 padding 10；第二个子项再隔 2 */
        @Expect(out[0].x, 30)
        @Expect(out[1].x, 32)
    }

    /* measure：宽度 = 内容宽 + 两侧内边距，高度 = 内边距 + 子项高度 + 间隔。 */
    @TestCase
    func measureIncludesPadding(): Unit {
        let (w, h) = measure(column([spacer(10.0), spacer(10.0)], gap: 6.0, padding: 16.0), 400.0)
        /* spacer 内容宽为 0，故宽度只剩两侧内边距 */
        @Expect(w, 32.0)
        /* 16*2 + 10 + 6 + 10 = 58 */
        @Expect(h, 58.0)
    }

    /* 空 column 的测高只剩内边距，用于占位块。 */
    @TestCase
    func emptyColumnMeasuresPadding(): Unit {
        let (_, h) = measure(column(Array<Element>(), gap: 6.0, padding: 12.0), 300.0)
        @Expect(h, 24.0)
    }
}
