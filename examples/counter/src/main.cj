package counter

import cangwu.core.*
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

    println("苍梧 GUI MVP — C ABI v${abiVersion()}")

    let app = App(WindowSpec(title: "Hello, 苍梧"))
    println("window created, entering event loop (close the window to exit)...")
    let code = app.run()
    println("event loop exited with code ${code}, closed=${app.isClosed()}")
    return code
}






