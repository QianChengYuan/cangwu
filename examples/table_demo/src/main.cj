package table_demo

import cangwu.core.*
import cangwu.ui.*
import cangwu.ffi.*
import std.collection.*
import std.sync.*

/* 500 行演示数据：编号 / 名称 / 状态 / 数量 */
func buildTable(): (Array<String>, Array<Array<String>>) {
    let headers = ["编号", "名称", "状态", "数量"]
    let rows = ArrayList<Array<String>>()
    var i: Int32 = 0
    while (i < 500) {
        let state = if (i % 5 == 0) { "待处理" } else if (i % 3 == 0) { "已完成" } else { "进行中" }
        rows.add(["#${i}", "物料 ${i}", state, "${i * 7 % 500}"])
        i = i + 1
    }
    return (headers, rows.toArray())
}

func runTableTest(): Int64 {
    let app = App(WindowSpec(title: "cangwu-table-test", width: 820.0, height: 720.0))
    let done = AtomicBool(false)
    let ok = AtomicBool(false)
    spawn {
        sleep(Duration.millisecond * 400)
        let (headers, rows) = buildTable()
        app.setTableData(headers, rows)
        app.setTableVisibleRows(10)
        app.setTableSelection(250)
        let (f1, l1, t1) = app.tableVisibleRange()
        let c0 = app.tableCellAt(0, 0)
        let c499 = app.tableCellAt(499, 2)
        let bad = app.tableCellAt(9999, 0)
        var pass = app.tableRowCount() == 500 && app.tableColumnCount() == 4
        pass = pass && t1 == 500
        pass = pass && f1 == 241 && l1 == 251
        pass = pass && app.tableSelection() == 250
        pass = pass && c0 == "#0" && c499 == "进行中"
        pass = pass && bad.size == 0
        app.setTableSelection(-5)
        let lo = app.tableSelection() == 0
        app.setTableSelection(99999)
        let hi = app.tableSelection() == 499
        app.setTableVisibleRows(20)
        let (f2, _, _) = app.tableVisibleRange()
        let shifted = f2 == 480
        app.setSelectOptions(["名称升序", "名称降序", "数量多到少"])
        let s0 = app.selectValue() == "名称升序"
        app.setSelectIndex(2)
        let s2 = app.selectValue() == "数量多到少"
        app.setSelectExpanded(true)
        let exp = app.selectIsExpanded()
        app.setSelectExpanded(false)
        println("[table-test] rows=${app.tableRowCount()} cols=${app.tableColumnCount()} range=(${f1},${l1},${t1})")
        println("[table-test] clamp lo=${lo} hi=${hi} shifted=${shifted} select=${s0}/${s2}/${exp}")
        print("[table-test] ok=")
        println(pass && lo && hi && shifted && s0 && s2)
        ok.store(pass && lo && hi && shifted && s0 && s2)
        done.store(true)
        app.close()
    }
    app.run()
    return if (ok.load()) { 0 } else { 1 }
}

main(args: Array<String>): Int64 {
    for (a in args) {
        if (a == "--table-test") {
            return runTableTest()
        }
    }
    let (headers, rows) = buildTable()
    let app = App(WindowSpec(title: "表格与下拉框 — 苍梧", width: 820.0, height: 720.0))
    app.setTableData(headers, rows)
    app.setTableVisibleRows(11)
    app.setSelectOptions(["名称升序", "名称降序", "数量多到少"])
    let sortOptions = ["名称升序", "名称降序", "数量多到少"]
    /* lambda 不能捕获可变局部变量：用一个不可变引用装载可变字段 */
    let qty = Quantity()
    app.setView(Some({
        => column([
            text("表格：表头固定，数据行按滚动位置虚拟化（共 500 行）"),
            spacer(8.0),
            table(headers, rows, app.tableSelection(), 11, {
                idx => println("[demo] table 选中第 ${idx} 行")
            }),
            spacer(8.0),
            column([
                text("下拉框（点击展开，↑↓ 选择，Enter/Esc 收起）"),
                spacer(4.0),
                select(sortOptions, app.selectIndex(), app.selectIsExpanded(), {
                    idx => println("[demo] 排序方式 -> ${sortOptions[Int64(idx)]}")
                })
            ]),
            spacer(8.0),
            row([
                rangeSlider("数量", qty.value, 0.0, 100.0, 5.0, { v => qty.value = v; println("[demo] 数量=${v}") }),
                text("  按 step=5 吸附")
            ]),
            spacer(4.0),
            text("当前：第 ${app.tableSelection()} 行 / ${app.tableRowCount()} 行")
        ])
    }))
    return app.run()
}

/* 演示用状态容器：字段可变，引用不可变，屏幕上只在视图重建时读取 */
class Quantity {
    public var value: Float64 = 30.0
}
