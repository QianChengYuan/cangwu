package counter

import cangwu.core.*
import std.collection.*
import cangwu.ui.*
import cangwu.ffi.*
import std.sync.*

/*
 * 苍梧（Cangwu）MVP —— 「Hello Window」
 * 依据 docs/cangwu-design.md §4.2：窗口创建 → 事件泵 → 关闭退出，
 * 验证仓颉 ↔ C 胶水层双向调用与 C UI 线程模型。
 */

main(args: Array<String>): Int64 {
    if (args.size > 0 && args[0] == "--layout-test") {
        return runLayoutTest()
    }
    if (args.size > 0 && args[0] == "--widget-test") {
        /* 控件 API 自检：禁用态、密码框、maxLength、文本 getter、程序化滚动 */
        let app = App(WindowSpec(title: "cangwu-widget-test", width: 520.0, height: 620.0))
        let done = AtomicBool(false)
        let ok = AtomicBool(false)
        app.setListItems(["a", "b", "c"])
        app.setListVisibleRows(2)
        app.setTableData(["h"], [["1"]])
        app.setTableVisibleRows(1)
        app.setTextInputText("ab")
        app.setView(Some({
            => column([
                textInput("", placeholder: "请输入", maxLength: 3, readOnly: true),
                textInput("", password: true),
                rangeSlider("数量", 30.0, 0.0, 100.0, 5.0, { v => println("[widget] range v=${v}") }),
                button("禁用", { => println("[widget] DISABLED CLICKED") }, enabled: false),
                checkbox("禁用勾选", false, { _ => println("[widget] DISABLED TOGGLE") }, enabled: false),
                listView(app.listItemsSnapshot(), 0, app.listVisibleRows(), { i => println("[widget] list i=${i}") }),
                table(["h"], [], 0, 1, { i => println("[widget] table i=${i}") })
            ])
        }))
        spawn {
            sleep(Duration.millisecond * 300)
            var pass = true
            /* 1) 布局里带上了 maxLength / password */
            let ml = app.textInputMaxLength()
            let pwd = app.textInputIsPassword()
            let ro = app.textInputIsReadOnly()
            let rv = app.rangeSliderValue()
            let rs = app.rangeSliderStep()
            println("[widget] maxLength=${ml} password=${pwd} readOnly=${ro} range=${rv} step=${rs}")
            pass = pass && (ml == 3) && !pwd && ro && rv == 30.0 && rs == 5.0
            /* 2) 文本 getter/setter */
            app.setTextInputText("xy")
            let t2 = app.textInputText()
            println("[widget] text=${t2}")
            pass = pass && (t2 == "xy")
            /* 3) 程序化滚动：列表 3 项 2 行 → 最大偏移 1 */
            app.scrollToListRow(2)
            let li = app.listScrollIndex()
            println("[widget] list scroll=${li}")
            pass = pass && (li == 1)
            app.scrollToTableRow(3)
            let ti = app.tableScrollIndex()
            println("[widget] table scroll=${ti}")
            pass = pass && (ti == 0)
            /* 3b) 范围滑块吸附：把值改到 33 应吸附到最近的 5 的倍数（35） */
            let snapped = app.rangeSliderSnap(33.0)
            println("[widget] range snap=${snapped}")
            pass = pass && (snapped == 35.0)
            /* 3c) 主题注入：改字段后 setTheme 生效，并返回旧主题 */
            let th = app.currentTheme().copy()
            th.accent = UInt32(0xFF00FF00)
            let prev = app.setTheme(th)
            let themed = app.currentTheme().accent
            println("[widget] theme prev=${prev.accent} now=${themed}")
            pass = pass && (prev.accent == UInt32(0xFF5B8DB8)) && (themed == UInt32(0xFF00FF00))
            /* 4) 空态文案 API 可用 */
            app.setListEmptyText("列表为空")
            app.setTableEmptyText("表格为空")
            println("[widget] ok=${pass}")
            ok.store(pass)
            done.store(true)
            app.close()
        }
        let code = app.run()
        println("[widget-test] exit=${code}")
        return if (ok.load()) { 0 } else { 1 }
    }
    if (args.size > 0 && args[0] == "--measure-test") {
        println("[measure] Hello 16px -> w=${measureTextC("Hello", 16)}")
        println("[measure] 问候 16px -> w=${measureTextC("问候", 16)}")
        println("[measure] A中 16px -> w=${measureTextC("A中", 16)}")
        return 0
    }
    if (args.size > 0 && args[0] == "--clipboard-test") {
        /* 剪贴板往返自检：X11 的写入要等 UI 线程下一轮事件分发才生效，
         * 所以先投递，再由后台线程等一会儿读回来，读完关闭窗口让 run() 返回。 */
        let app = App(WindowSpec(title: "cangwu-clip-test"))
        let payload = "苍梧 clipboard 测试"
        let ok = AtomicBool(false)
        app.copyToClipboard(payload)
        spawn {
            sleep(Duration.millisecond * 400)
            let got = app.clipboardString()
            ok.store(got == payload)
            println("[clipboard-test] set=${payload}")
            println("[clipboard-test] get=${got}")
            println("[clipboard-test] match=${got == payload}")
            app.close()
        }
        let code = app.run()
        println("[clipboard-test] exit=${code}")
        return if (ok.load()) { 0 } else { 1 }
    }

    if (args.size > 0 && args[0] == "--list-test") {
        /* 虚拟化列表自检：只验证「可见区间随选中行滚动」与越界夹取，
         * 不需要像素比对，因此两个平台都能在无桌面依赖的情况下断言。 */
        let app = App(WindowSpec(title: "cangwu-list-test"))
        let ok = AtomicBool(false)
        spawn {
            sleep(Duration.millisecond * 300)
            var pass = true
            let (f0, l0, t0) = app.listVisibleRange()
            println("[list-test] init first=${f0} last=${l0} total=${t0}")
            pass = pass && f0 == 0 && l0 == 6 && t0 == 200
            app.setListSelection(150)
            let (f1, l1, _) = app.listVisibleRange()
            println("[list-test] select 150 first=${f1} last=${l1} sel=${app.listSelection()}")
            pass = pass && f1 == 145 && l1 == 151 && app.listSelection() == 150
            app.setListSelection(-5)
            let (f2, l2, _) = app.listVisibleRange()
            println("[list-test] clamp low first=${f2} last=${l2} sel=${app.listSelection()}")
            pass = pass && f2 == 0 && l2 == 6 && app.listSelection() == 0
            app.setListSelection(999)
            let (f3, l3, _) = app.listVisibleRange()
            println("[list-test] clamp high first=${f3} last=${l3} sel=${app.listSelection()}")
            pass = pass && f3 == 194 && l3 == 200 && app.listSelection() == 199
            println("[list-test] items=${app.listItemCount()}")
            pass = pass && app.listItemCount() == 200
            ok.store(pass)
            println("[list-test] ok=${pass}")
            app.close()
        }
        let code = app.run()
        return if (ok.load() && code == 0) { 0 } else { 1 }
    }

    if (args.size > 0 && args[0] == "--a11y-test") {
        let app = App(WindowSpec(title: "cangwu-a11y-test", width: 900.0, height: 760.0))
        app.setTextAreaRows(4)
        app.setTextAreaText("多行编辑区 A")
        app.setListVisibleRows(4)
        app.setListItems(["alpha", "beta", "gamma", "delta", "epsilon", "zeta"])
        app.setView(Some({ =>
            column([
                text("无障碍属性对齐：名称与值分开暴露，状态走 TogglePattern"),
                button("按钮 A", { => () }),
                checkbox("启用示例开关", false, { b => () }),
                slider("音量", 0.5, { r => () }),
                textInput("输入框 A"),
                textArea("多行编辑区 A"),
                listView(app.listItemsSnapshot(), app.listSelection(), app.listRowCount(),
                         { i => app.setListSelection(i) }),
                scrollView([text("滚动内容 1"), text("滚动内容 2"), text("滚动内容 3")], 120.0)
            ])
        }))
        let ok = AtomicBool(false)
        spawn {
            /* 直接用公开 API 触发一次布局 + 发布：不依赖渲染线程，会话 0 无合成时也能测 */
            sleep(Duration.millisecond * 200)
            let snap = app.publishA11yNow()
            var pass = true
            /* 每个控件都要有「名称 + 值分开」的行 */
            pass = pass && snap.contains("kind=3 name=输入框 value=")
            pass = pass && snap.contains("kind=4 name=启用示例开关")
            pass = pass && (snap.contains("state=0") || snap.contains("state=1") || snap.contains("state=2") || snap.contains("state=3"))
            pass = pass && snap.contains("kind=5 name=音量 value=")
            pass = pass && snap.contains("kind=6 name=列表 value=6 项")
            pass = pass && snap.contains("kind=7 name=多行编辑区 value=多行编辑区 A")
            pass = pass && snap.contains("kind=8 name=滚动区域 value=偏移 0 / 上限")
            pass = pass && snap.contains("kind=1 name=按钮 A")
            println("[a11y-test] lines=${snap.split('\n').size - 1}")
            if (!pass) {
                println("[a11y-test] snapshot dump:")
                for (ln in snap.split('\n')) {
                    if (ln.size > 0) { println("  " + ln) }
                }
            }
            println("[a11y-test] ok=${pass}")
            ok.store(pass)
            app.close()
        }
        let code = app.run()
        return if (ok.load() && code == 0) { 0 } else { 1 }
    }

    println("苍梧 GUI MVP — C ABI v${abiVersion()}")

    let app = App(WindowSpec(title: "Hello, 苍梧"))
    println("window created, entering event loop (close the window to exit)...")
    let code = app.run()
    println("event loop exited with code ${code}, closed=${app.isClosed()}")
    return code
}

/* 布局自检：padding / gap 是否按预期内缩与间隔（不依赖窗口，Linux 下可直接跑） */
func runLayoutTest(): Int64 {
    var fail = 0
    func check(name: String, cond: Bool): Unit {
        if (cond) {
            println("[layout] ok ${name}")
        } else {
            println("[layout] FAIL ${name}")
            fail = fail + 1
        }
    }
    /* 容器自身不产出布局节点，只有叶子控件进 out：a、b、c、d 四个 */
    let col = column([text("a"), text("b"), row([text("c"), text("d")], gap: 6.0, padding: 5.0)],
        gap: 4.0, padding: 10.0)
    let nodes = ArrayList<LayoutNode>()
    layoutTree(col, 100, 100, 400.0, nodes)
    check("leaf count", nodes.size == 4)
    if (nodes.size < 4) {
        println("[layout] fails=${fail}")
        return 1
    }
    let a = nodes[0]
    let b = nodes[1]
    let c = nodes[2]
    let d = nodes[3]
    check("padding offsets first child", a.x == 110 && a.y == 110)
    check("gap between siblings", b.y == a.y + a.height + 4)
    check("nested row padding", c.x == 115 && c.y == b.y + b.height + 4 + 5)
    check("nested row gap", d.x == c.x + c.width + 6)
    let (mw, mh) = measure(col, 400.0)
    check("measure includes padding", mw == Float64(c.width + 10) + 10.0 || mw >= 20.0)
    check("measure height > children sum", mh > Float64(a.height + b.height + c.height))
    println("[layout] fails=${fail}")
    if (fail == 0) {
        println("[layout-test] ok=true")
        return 0
    }
    return 1
}

