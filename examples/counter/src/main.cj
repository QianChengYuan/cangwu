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
        app.setListRows(4)
        app.setListItems(["alpha", "beta", "gamma", "delta", "epsilon", "zeta"])
        app.setView(Some({ =>
            column([
                text("无障碍属性对齐：名称与值分开暴露，状态走 TogglePattern"),
                button("按钮 A", { => () }),
                checkbox("启用示例开关", false, { b => () }),
                slider("音量", 0.5, { r => () }),
                textInput("输入框 A"),
                textArea("多行编辑区 A"),
                listView(app.listItemsView(), app.listSelection(), app.listScrollIndex(),
                         app.listRowCount(), { i => app.setListSelection(i) }),
                scrollView([text("滚动内容 1"), text("滚动内容 2"), text("滚动内容 3")],
                           120.0, app.scrollOffset())
            ])
        }))
        let ok = AtomicBool(false)
        spawn {
            /* 首帧渲染后才会发布无障碍快照，轮询等待避免抢跑 */
            var snap = ""
            var tries: Int32 = 0
            while (snap.isEmpty() && tries < 120) {
                sleep(Duration.millisecond * 100)
                snap = app.accessibilitySnapshot()
                tries = tries + 1
            }
            var pass = true
            /* 每个控件都要有「名称 + 值分开」的行 */
            pass = pass && snap.contains("kind=3 name=输入框 value=")
            pass = pass && snap.contains("kind=4 name=启用示例开关")
            pass = pass && snap.contains("state=0") || snap.contains("state=1")
            pass = pass && snap.contains("kind=5 name=音量 value=")
            pass = pass && snap.contains("kind=6 name=列表 value=6 项")
            pass = pass && snap.contains("kind=7 name=多行编辑区 value=多行编辑区 A")
            pass = pass && snap.contains("kind=8 name=滚动区域 value=偏移 0 / 上限")
            pass = pass && snap.contains("kind=1 name=按钮 A")
            println("[a11y-test] lines=${snap.split('\n').size - 1}")
            if (!ok.load()) {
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






