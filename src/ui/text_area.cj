package cangwu.ui

import cangwu.core.*
import cangwu.ffi.*
import std.collection.*
import std.sync.*

extend App {
    func taText(): String {
        return this.joinChars(this.taChars)
    }

    /* 折行宽度：节点内宽减去左右内边距与滚动条宽度 */

    func taWrapWidth(): Float64 {
        let nodes = ArrayList<LayoutNode>()
        this.sizeLock.lock()
        let (w, s) = try { (this.renderW, this.renderScale) } finally { this.sizeLock.unlock() }
        layoutTreeWithScroll(this.view(), 24, 24, Float64(w) / Float64(s), nodes, this.scrollProvider())
        for (n in nodes) {
            if (n.kind == 7) {
                let ww = Float64(n.width) - 22.0
                /* 首帧前 renderW 可能为 0，此时退回默认宽度，避免每个字符都折行 */
                return if (ww > 80.0) { ww } else { 458.0 }
            }
        }
        return 458.0
    }


    func taLines(wrapW: Float64): ArrayList<InputLine> {
        let lines = ArrayList<InputLine>()
        var cur = ArrayList<String>()
        var w = 0.0
        var start: Int32 = 0
        var i: Int32 = 0
        for (ch in this.taChars) {
            if (ch == "\n") {
                lines.add(InputLine(start, this.joinChars(cur), w))
                cur = ArrayList<String>()
                w = 0.0
                start = i + 1
            } else {
                let cw = textWidth(ch, 16.0)
                if (cur.size > 0 && w + cw > wrapW) {
                    lines.add(InputLine(start, this.joinChars(cur), w))
                    cur = ArrayList<String>()
                    w = 0.0
                    start = i
                }
                cur.add(ch)
                w = w + cw
            }
            i++
        }
        lines.add(InputLine(start, this.joinChars(cur), w))
        return lines
    }


    func taLineOf(lines: ArrayList<InputLine>): Int32 {
        var idx: Int32 = 0
        var i: Int32 = 0
        for (ln in lines) {
            if (this.taCaret >= ln.start) { idx = i }
            i++
        }
        return idx
    }


    func taEnsureVisible(): Unit {
        let lines = this.taLines(this.taWrapWidth())
        let cl = this.taLineOf(lines)
        let rows: Int32 = if (this.taRows > 0) { this.taRows } else { Int32(1) }
        if (cl < this.taScroll) { this.taScroll = cl }
        if (cl > this.taScroll + rows - 1) { this.taScroll = cl - rows + 1 }
        if (this.taScroll < 0) { this.taScroll = 0 }
    }


    func taSnapshot(): Unit {
        let copy = ArrayList<String>()
        for (ch in this.taChars) { copy.add(ch) }
        this.taUndo.add(EditState(copy, this.taCaret, this.taAnchor))
        if (this.taUndo.size > 100) { this.taUndo.remove(at: 0) }
        this.taRedo.clear()
    }


    func taApplyState(st: EditState): Unit {
        let copy = ArrayList<String>()
        for (ch in st.chars) { copy.add(ch) }
        this.taChars = copy
        this.taCaret = st.caret
        this.taAnchor = st.anchor
        this.taEnsureVisible()
        this.requestRedraw()
    }


    func taUndoStep(): Unit {
        if (this.taUndo.isEmpty()) { println("[undo] empty"); return }
        let copy = ArrayList<String>()
        for (ch in this.taChars) { copy.add(ch) }
        this.taRedo.add(EditState(copy, this.taCaret, this.taAnchor))
        let st = this.taUndo.remove(at: this.taUndo.size - 1)
        this.taApplyState(st)
        println("[undo] len=${this.taChars.size} caret=${this.taCaret}")
    }


    func taRedoStep(): Unit {
        if (this.taRedo.isEmpty()) { println("[redo] empty"); return }
        let copy = ArrayList<String>()
        for (ch in this.taChars) { copy.add(ch) }
        this.taUndo.add(EditState(copy, this.taCaret, this.taAnchor))
        let st = this.taRedo.remove(at: this.taRedo.size - 1)
        this.taApplyState(st)
        println("[redo] len=${this.taChars.size} caret=${this.taCaret}")
    }


    func taSelRange(): (Int32, Int32) {
        let a = if (this.taAnchor < this.taCaret) { this.taAnchor } else { this.taCaret }
        let b = if (this.taAnchor < this.taCaret) { this.taCaret } else { this.taAnchor }
        return (a, b)
    }


    func taDeleteRange(a: Int32, b: Int32): Unit {
        var i = Int32(this.taChars.size) - 1
        while (i >= b) {
            this.taChars.remove(at: Int64(i))
            i--
        }
        i = b - 1
        while (i >= a) {
            this.taChars.remove(at: Int64(i))
            i--
        }
    }


    func taInsertText(text: String): Unit {
        let (a, b) = this.taSelRange()
        if (a != b) { this.taDeleteRange(a, b) }
        this.taCaret = a
        var at = this.taCaret
        if (at < 0) { at = 0 }
        if (at > Int32(this.taChars.size)) { at = Int32(this.taChars.size) }
        var ins: Int32 = 0
        for (r in text.runes()) {
            this.taChars.add(String(r), at: Int64(at + ins))
            ins++
        }
        this.taCaret = at + ins
        this.taAnchor = this.taCaret
        this.taEnsureVisible()
    }


    func taDeleteBackward(): Unit {
        let (a, b) = this.taSelRange()
        if (a != b) {
            this.taDeleteRange(a, b)
            this.taCaret = a
            this.taAnchor = a
        } else if (this.taCaret > 0) {
            this.taChars.remove(at: Int64(this.taCaret - 1))
            this.taCaret = this.taCaret - 1
            this.taAnchor = this.taCaret
        }
        this.taEnsureVisible()
    }


    func taSubstring(from: Int32, to: Int32): String {
        var s = ""
        var i: Int32 = 0
        for (ch in this.taChars) {
            if (i >= from && i < to) { s = s + ch }
            i++
        }
        return s
    }


    func taSelectedText(): String {
        let (a, b) = this.taSelRange()
        return this.taSubstring(a, b)
    }


    func taCopy(): Unit {
        let s = this.taSelectedText()
        if (s.size == 0) {
            println("[clipboard] copy empty")
            return
        }
        println("[clipboard] copy len=${s.size} st=${setClipboardText(s)}")
    }


    func taCut(): Unit {
        if (this.taSelectedText().size == 0) {
            println("[clipboard] copy empty")
            return
        }
        this.taSnapshot()
        this.taCopy()
        let (a, b) = this.taSelRange()
        this.taDeleteRange(a, b)
        this.taCaret = a
        this.taAnchor = a
        this.taEnsureVisible()
        this.requestRedraw()
    }


    func taPaste(): Unit {
        let s = clipboardText()
        if (s.size == 0) {
            println("[clipboard] paste empty")
            return
        }
        this.taSnapshot()
        this.taInsertText(s)
        println("[clipboard] paste len=${s.size} now=${this.taChars.size} caret=${this.taCaret}")
        this.requestRedraw()
    }


    func taMoveLine(dir: Int32, wider: Bool): Unit {
        let lines = this.taLines(this.taWrapWidth())
        let cl = this.taLineOf(lines)
        var target = cl + dir
        if (target < 0) { target = 0 }
        if (target >= Int32(lines.size)) { target = Int32(lines.size) - 1 }
        let curLn = lines[Int64(cl)]
        let col = this.taCaret - curLn.start
        let tgt = lines[Int64(target)]
        let len = Int32(tgt.text.size)
        this.taCaret = tgt.start + (if (col > len) { len } else { col })
        if (!wider) { this.taAnchor = this.taCaret }
        this.taEnsureVisible()
        this.requestRedraw()
    }


    func taMoveChar(delta: Int32, wider: Bool): Unit {
        this.taCaret = this.taCaret + delta
        if (this.taCaret < 0) { this.taCaret = 0 }
        if (this.taCaret > Int32(this.taChars.size)) { this.taCaret = Int32(this.taChars.size) }
        if (!wider) { this.taAnchor = this.taCaret }
        this.taEnsureVisible()
        this.requestRedraw()
    }


    func taLineEdge(toEnd: Bool, wider: Bool): Unit {
        let lines = this.taLines(this.taWrapWidth())
        let cl = this.taLineOf(lines)
        let ln = lines[Int64(cl)]
        this.taCaret = if (toEnd) { ln.start + Int32(ln.text.size) } else { ln.start }
        if (!wider) { this.taAnchor = this.taCaret }
        this.taEnsureVisible()
        this.requestRedraw()
    }

    /* 把 DIP 坐标映射成光标下标：折行与行高必须与渲染完全一致，
     * 水平方向按**逐字前缀宽度**比较（中英混排时平均字宽会偏，导致光标错位）。 */

    func taCaretAt(nodeX: Int32, nodeY: Int32, x: Float32, y: Float32): Int32 {
        let lines = this.taLines(this.taWrapWidth())
        if (lines.size == 0) {
            return 0
        }
        let lineH = textHeight(16.0)
        let rel = Float64(y - Float32(nodeY) - 8.0)
        var li: Int32 = if (rel <= 0.0) { 0 } else { Int32(rel / lineH) }
        if (li >= Int32(lines.size)) { li = Int32(lines.size) - 1 }
        li = li + this.taScroll
        if (li >= Int32(lines.size)) { li = Int32(lines.size) - 1 }
        if (li < 0) { li = 0 }
        let ln = lines[Int64(li)]
        let local = Float64(x - Float32(nodeX) - 8.0)
        let cnt: Int32 = Int32(ln.text.size)
        var best: Int32 = ln.start
        var bestD: Float64 = 1.0e18
        var i: Int32 = 0
        while (i <= cnt) {
            let w = textWidth(this.taSubstring(ln.start, ln.start + i), 16.0)
            let d = if (w < local) { local - w } else { w - local }
            if (d < bestD) {
                bestD = d
                best = ln.start + i
            }
            i++
        }
        return best
    }


    func taSetCaretAt(nodeX: Int32, nodeY: Int32, x: Float32, y: Float32): Unit {
        let best = this.taCaretAt(nodeX, nodeY, x, y)
        this.taCaret = best
        this.taAnchor = best
        this.taEnsureVisible()
        this.requestRedraw()
    }

    /* 供测试/自动化：DIP 坐标 → 多行区光标下标（找不到多行区返回 -1） */

    public func textAreaCaretForPoint(dipX: Float32, dipY: Float32): Int32 {
        let nodes = ArrayList<LayoutNode>()
        this.sizeLock.lock()
        let (w, s) = try { (this.renderW, this.renderScale) } finally { this.sizeLock.unlock() }
        layoutTreeWithScroll(this.view(), 24, 24, Float64(w) / Float64(s), nodes, this.scrollProvider())
        for (n in nodes) {
            if (n.kind == 7) {
                return this.taCaretAt(n.x, n.y, dipX, dipY)
            }
        }
        return -1
    }

    /* ---- 通用滚动容器 ---- */

    /* 命中点所在滚动容器的节点下标；空白区域也要能滚，所以单独查 kind 8 */

    func focusIsTextArea(): Bool {
        let nodes = ArrayList<LayoutNode>()
        this.sizeLock.lock()
        let (w, s) = try { (this.renderW, this.renderScale) } finally { this.sizeLock.unlock() }
        layoutTreeWithScroll(this.view(), 24, 24, Float64(w) / Float64(s), nodes, this.scrollProvider())
        var k: Int32 = 0
        for (n in nodes) {
            if (this.isFocusableKind(n.kind)) {
                if (k == this.focusIdx) { return n.kind == 7 }
                k++
            }
        }
        return false
    }

    /* ---- 表格 API ---- */


    public func setTextAreaText(text: String): Unit {
        let chars = ArrayList<String>()
        for (r in text.runes()) { chars.add(String(r)) }
        this.taChars = chars
        this.taCaret = Int32(chars.size)
        this.taAnchor = this.taCaret
        this.taScroll = 0
        this.taEnsureVisible()
        this.requestRedraw()
    }


    public func textAreaText(): String {
        return this.taText()
    }


    public func textAreaLineCount(): Int32 {
        return Int32(this.taLines(this.taWrapWidth()).size)
    }


    public func textAreaVisibleRange(): (Int32, Int32, Int32) {
        let total = Int32(this.taLines(this.taWrapWidth()).size)
        let rows: Int32 = if (this.taRows > 0) { this.taRows } else { Int32(1) }
        let first = this.taScroll
        var last = first + rows
        if (last > total) { last = total }
        return (first, last, total)
    }


    public func textAreaCaret(): Int32 {
        return this.taCaret
    }

    /* 在光标处插入文本（示例的工具栏 / 测试脚本都用它，不需要伪造键盘事件） */

    public func insertTextArea(text: String): Unit {
        this.taSnapshot()
        this.taInsertText(text)
        this.requestRedraw()
    }


    public func undoTextArea(): Unit {
        this.taUndoStep()
    }


    public func setTextAreaRows(rows: Int32): Unit {
        this.taRows = if (rows < 1) { 1 } else { rows }
        this.taEnsureVisible()
    }

}
