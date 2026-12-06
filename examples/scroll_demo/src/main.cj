package scroll_demo

import cangwu.core.*
import cangwu.ui.*
import std.sync.*
import std.collection.*

/*
 * 通用滚动容器示例：scrollView(children, height, scroll)。
 * 子元素按 Column 规则布局，超出视口的部分被裁剪（绘制与命中共用同一个裁剪矩形）；
 * 滚轮在视口内滚动 40 DIP/格（PageUp 双倍），偏移自动夹在 [0, content-viewport]。
 */
main(args: Array<String>): Int64 {
    if (args.size > 0 && args[0] == "--scroll-test") {
        return runScrollTest()
    }
    let app = App(WindowSpec(title: "苍梧 滚动容器", width: 820.0, height: 640.0))
    app.setView(Some({ =>
        scrollView(buildRows(20), 420.0, app.scrollOffset())
    }))
    app.run()
    return 0
}

func buildRows(n: Int32): Array<Element> {
    let rows = ArrayList<Element>()
    rows.add(text("滚动容器（ScrollView）：滚轮在视口内滚动，超出部分被裁剪"))
    var i: Int32 = 0
    while (i < n) {
        rows.add(text("第 ${i + 1} 行：子元素按 Column 布局，视口外的内容不绘制也不可点"))
        i++
    }
    return rows.toArray()
}

func runScrollTest(): Int64 {
    let app = App(WindowSpec(title: "cangwu-scroll-test", width: 900.0, height: 700.0))
    app.setView(Some({ => scrollView(buildRows(20), 300.0, app.scrollOffset()) }))
    let ok = AtomicBool(false)
    spawn {
        sleep(Duration.millisecond * 500)
        var good = true
        let content = app.scrollContentHeight()
        let viewport = app.scrollViewportHeight()
        let maxOff = app.scrollMax()
        if (content <= viewport || viewport != 300) {
            good = false
            println("[scroll-test] content=${content} viewport=${viewport} expect content>300?")
        }
        /* 夹取：超上限收回到 max，负值收到 0 */
        app.setScrollOffset(99999)
        if (app.scrollOffset() != maxOff) {
            good = false
            println("[scroll-test] clamp high=${app.scrollOffset()} expect ${maxOff}")
        }
        app.setScrollOffset(-5)
        if (app.scrollOffset() != 0) {
            good = false
            println("[scroll-test] clamp low=${app.scrollOffset()} expect 0")
        }
        app.setScrollOffset(80)
        if (app.scrollOffset() != 80) {
            good = false
            println("[scroll-test] set 80 -> ${app.scrollOffset()}")
        }
        println("[scroll-test] content=${content} viewport=${viewport} max=${maxOff} offset=${app.scrollOffset()}")
        ok.store(good)
        println("[scroll-test] ok=${good}")
        app.close()
    }
    app.run()
    return if (ok.load()) { 0 } else { 1 }
}
