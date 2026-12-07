/*
 * 苍梧单元测试：滚动容器的布局与偏移注入
 *
 * layoutTreeWithScroll 的 scrollOf(kind, elementScroll) 是「App 状态 → 布局」的
 * 唯一通道；这里验证注入值确实写进节点、裁剪矩形覆盖子项、内容高度计算正确。
 */
package cangwu.tests

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import cangwu.core.*

@Test
class ScrollLayoutTest {
    /* 注入 50 的偏移：节点 scroll 记录 50，首个子项上移 50，裁剪区等于视口。 */
    @TestCase
    func injectedOffsetMovesChildren(): Unit {
        let el = scrollView([spacer(20.0), spacer(20.0)], 100.0)
        let out = ArrayList<LayoutNode>()
        layoutTreeWithScroll(el, 10, 40, 300.0, out) { kind, st => if (kind == 8) { 50 } else { st } }
        @Expect(out.size, 3)
        let n = out[0]
        @Expect(n.kind, 8)
        @Expect(n.scroll, 50)
        @Expect(n.height, 100)
        @Expect(n.y, 40)
        @Expect(out[1].y, -10)
        @Expect(out[2].y, 26)
        @Expect(out[1].clipY0, 40)
        @Expect(out[1].clipY1, 140)
    }

    /* 不注入（恒等）时行为与旧 layoutTree 一致。 */
    @TestCase
    func identityProvider(): Unit {
        let el = scrollView([spacer(20.0)], 100.0)
        let out = ArrayList<LayoutNode>()
        layoutTree(el, 0, 0, 300.0, out)
        @Expect(out[0].scroll, 0)
        @Expect(out[1].y, 0)
    }

    /* 内容高度（sel）= 子项总高 + 间隔，供滚动条与夹取使用。 */
    @TestCase
    func contentHeight(): Unit {
        let el = scrollView([spacer(20.0), spacer(30.0), spacer(40.0)], 100.0)
        let out = ArrayList<LayoutNode>()
        layoutTreeWithScroll(el, 0, 0, 300.0, out) { kind, st => if (kind == 8) { 0 } else { st } }
        /* 20 + 16 + 30 + 16 + 40 = 122 */
        @Expect(out[0].sel, 122)
    }
}
