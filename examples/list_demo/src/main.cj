package list_demo

import cangwu.core.*
import cangwu.ui.*
import cangwu.ffi.*
import std.collection.*
import std.sync.*

/*
 * 苍梧（Cangwu）示例 —— 虚拟化列表
 *
 * 演示 setView 自定义视图 + ListView：1000 项数据只绘制可见的 12 行，
 * 滚轮滚动、方向键/PageUp/PageDown 移动选中行、点击选中、Enter 输出选中项。
 *
 * 自检模式：`main --list-test`，只验证可见区间与越界夹取，不做像素比对。
 */

let kTotal: Int32 = 1000
let kRows: Int32 = 12

func buildItems(): Array<String> {
    var items = ArrayList<String>()
    var i: Int32 = 0
    while (i < kTotal) {
        items.add("条目 #${i} — 虚拟化列表只绘制可见行")
        i++
    }
    return items.toArray()
}

main(args: Array<String>): Int64 {
    if (args.size > 0 && args[0] == "--list-test") {
        return runListTest()
    }

    let app = App(WindowSpec(title: "苍梧 · 虚拟化列表", width: 760.0, height: 640.0))
    app.setListItems(buildItems())
    app.setListVisibleRows(kRows)
    app.setView(Some({ =>
        column([
            text("虚拟化列表：${app.listItemCount()} 条数据，可见 ${app.listRowCount()} 行"),
            spacer(8.0),
            text("滚轮滚动 / 方向键移动选中 / PageUp·PageDown 翻页 / Enter 输出选中项"),
            spacer(12.0),
            listView(app.listItemsSnapshot(), app.listSelection(), app.listRowCount(),
                { i =>
                    app.setListSelection(i)
                    println("[demo] 点击选中 idx=${app.listSelection()} item=${app.listTextAt(app.listSelection())}")
                }),
            spacer(12.0),
            text("当前选中：${app.listSelection()} → ${app.listTextAt(app.listSelection())}")
        ])
    }))
    let code = app.run()
    println("event loop exited with code ${code}, closed=${app.isClosed()}")
    return code
}

func runListTest(): Int64 {
    let app = App(WindowSpec(title: "cangwu-list-test"))
    app.setListItems(buildItems())
    app.setListVisibleRows(kRows)
    let ok = AtomicBool(false)
    spawn {
        sleep(Duration.millisecond * 300)
        var pass = true
        let (f0, l0, t0) = app.listVisibleRange()
        println("[list-test] init first=${f0} last=${l0} total=${t0}")
        pass = pass && f0 == 0 && l0 == kRows && t0 == kTotal
        app.setListSelection(150)
        let (f1, l1, _) = app.listVisibleRange()
        println("[list-test] select 150 first=${f1} last=${l1} sel=${app.listSelection()}")
        pass = pass && f1 == 150 - kRows + 1 && l1 == 151 && app.listSelection() == 150
        app.setListSelection(-5)
        let (f2, l2, _) = app.listVisibleRange()
        println("[list-test] clamp low first=${f2} last=${l2} sel=${app.listSelection()}")
        pass = pass && f2 == 0 && l2 == kRows && app.listSelection() == 0
        app.setListSelection(99999)
        let (f3, l3, _) = app.listVisibleRange()
        println("[list-test] clamp high first=${f3} last=${l3} sel=${app.listSelection()}")
        pass = pass && l3 == kTotal && app.listSelection() == kTotal - 1
        app.setListVisibleRows(20)
        let (f4, _, _) = app.listVisibleRange()
        println("[list-test] rows20 first=${f4} sel=${app.listSelection()}")
        pass = pass && app.listRowCount() == 20 && f4 == kTotal - 20
        println("[list-test] items=${app.listItemCount()} text@0=${app.listTextAt(0)}")
        pass = pass && app.listItemCount() == kTotal
        ok.store(pass)
        println("[list-test] ok=${pass}")
        app.close()
    }
    let code = app.run()
    return if (ok.load() && code == 0) { 0 } else { 1 }
}
