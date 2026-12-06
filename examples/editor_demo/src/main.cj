package editor_demo

import cangwu.core.*
import cangwu.ui.*
import std.sync.*

/*
 * 多行编辑器示例：Element.TextArea + setView。
 * 编辑状态由框架持有（同一窗口内一个多行区，与输入框同属 MVP 范围），
 * 通过 App.setTextAreaText / textAreaText / textAreaLineCount / textAreaVisibleRange 读写。
 */
main(args: Array<String>): Int64 {
    if (args.size > 0 && args[0] == "--textarea-test") {
        return runTextAreaTest()
    }
    let app = App(WindowSpec(title: "苍梧 多行编辑器", width: 820.0, height: 640.0))
    app.setTextAreaText("第一行：苍梧的多行编辑区。\n第二行：Enter 换行，↑↓ 在行间移动，PgUp/PgDn 翻页。\n第三行：Ctrl+C / V / X 走剪贴板，Ctrl+Z / Y 撤销重做。")
    app.setView(Some({ =>
        column([
            text("多行编辑区（TextArea）：只绘制可见行，滚轮在框内滚动"),
            spacer(12.0),
            textArea("在这里输入……支持中文、换行与粘贴"),
            spacer(12.0),
            text("Shift+方向键扩展选区；双击不选词（多行区保持简单语义）")
        ])
    }))
    println("[editor] 启动：textAreaLineCount=${app.textAreaLineCount()} caret=${app.textAreaCaret()}")
    app.run()
    return 0
}

func runTextAreaTest(): Int64 {
    let app = App(WindowSpec(title: "cangwu-textarea-test", width: 900.0, height: 700.0))
    app.setView(Some({ => column([textArea("请输入")]) }))
    let ok = AtomicBool(false)
    spawn {
        sleep(Duration.millisecond * 500)
        var good = true
        /* 1. 空文本：一行 */
        app.setTextAreaText("")
        let lc1 = app.textAreaLineCount()
        if (lc1 != 1) {
            good = false
            println("[textarea-test] empty lines=${lc1} expect 1")
        }
        /* 2. 显式换行：两行，光标在末尾 */
        app.setTextAreaText("abc\ndef")
        let lc2 = app.textAreaLineCount()
        let cp2 = app.textAreaCaret()
        if (lc2 != 2 || cp2 != 7) {
            good = false
            println("[textarea-test] two lines=${lc2} caret=${cp2} expect 2/7")
        }
        /* 3. 长文本自动折行：200 个字符至少折成 2 行以上 */
        var long = ""
        var i: Int32 = 0
        while (i < 200) {
            long = long + "x"
            i++
        }
        app.setTextAreaText(long)
        let lc3 = app.textAreaLineCount()
        if (lc3 <= 2) {
            good = false
            println("[textarea-test] wrap lines=${lc3} expect >2")
        }
        /* 4. 可见区间夹取：行数不足时 last <= total，first 不越界 */
        app.setTextAreaText("一行")
        let (first, last, total) = app.textAreaVisibleRange()
        if (first != 0 || last > total || total != 1) {
            good = false
            println("[textarea-test] range=(${first},${last},${total}) expect (0,1,1)")
        }
        /* 5. 行数设置不影响数据 */
        app.setTextAreaRows(5)
        let (f2, l2, t2) = app.textAreaVisibleRange()
        if (f2 != 0 || l2 - f2 > 5 || t2 != 1) {
            good = false
            println("[textarea-test] rows5 range=(${f2},${l2},${t2})")
        }
        /* 6. 光标处插入 + 撤销：ab -> abcd -> ab */
        app.setTextAreaText("ab")
        app.insertTextArea("cd")
        let ins6 = app.textAreaText()
        app.undoTextArea()
        let undo6 = app.textAreaText()
        if (ins6 != "abcd" || undo6 != "ab") {
            good = false
            println("[textarea-test] insert='${ins6}' undo='${undo6}' expect abcd/ab")
        }
        /* 7. 鼠标点击位置 → 光标下标（中英混排必须按逐字前缀宽度，不能按平均字宽） */
        app.setTextAreaText("A中文B")
        let inner = 24.0 + 8.0
        let c1 = app.textAreaCaretForPoint(Float32(inner + textWidth("A", 16.0)), 0.0)
        let c2 = app.textAreaCaretForPoint(Float32(inner + textWidth("A中", 16.0)), 0.0)
        let c3 = app.textAreaCaretForPoint(Float32(inner + textWidth("A中文", 16.0)), 0.0)
        let cEnd = app.textAreaCaretForPoint(Float32(inner + 999.0), 0.0)
        if (c1 != 1 || c2 != 2 || c3 != 3 || cEnd != 4) {
            good = false
            println("[textarea-test] caret map c1=${c1} c2=${c2} c3=${c3} end=${cEnd} expect 1/2/3/4")
        }
        println("[textarea-test] lines empty=${lc1} two=${lc2} wrapped=${lc3} total=${total} insert=${ins6} undo=${undo6} caret=${c1}/${c2}/${c3}/${cEnd}")
        ok.store(good)
        println("[textarea-test] ok=${good}")
        app.close()
    }
    app.run()
    return if (ok.load()) { 0 } else { 1 }
}
