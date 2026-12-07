package cangwu.ui

import cangwu.core.*
import cangwu.ffi.*
import std.collection.*
import std.sync.*
import std.time.DateTime

extend App {
    func typedText(): String {
        var s = ""
        for (t in this.typed) {
            s = s + t
        }
        return s
    }


    func preeditText(): String {
        var s = ""
        for (t in this.preedit) {
            s = s + t
        }
        return s
    }


    func codepointToString(cp: Int32): String {
        if (cp < 0 || cp > 0x10FFFF) {
            return "?"
        }
        return String(Rune(cp))
    }

    /* 视图函数：由状态派生元素树（§3.3 单向数据流） */

    func reportKey(down: Bool, e: CwEvent): Unit {
        if (down) {
            this.handleShortcut(Int32(e.a), e.flags)
        }
        let ke = KeyEvent(vk: e.a, modifiers: e.flags, down: down)
        var mods = ""
        if (ke.shift()) { mods = mods + "shift " }
        if (ke.ctrl()) { mods = mods + "ctrl " }
        if (ke.alt()) { mods = mods + "alt " }
        let phase = if (down) { "down" } else { "up" }
        println("[key] ${phase} vk=${ke.vk} mods=${mods}")
    }

    /* 键盘焦点与快捷键：输入框获得焦点时方向键移动光标/选择，否则方向键调滑块 */

    /* 单行输入框文本：读返回当前内容，写会重置缓冲并把光标放到末尾（供 App API 使用） */
    /* 在元素树里找第一个输入框（不触发布局/文字度量，避免跨线程调用 GDI） */
    private func firstTextInputSpec(el: Element): Option<(String, Int32, Bool, Bool)> {
        match (el) {
            case TextInput(_, ph, ml, pwd, ro) => return Some((ph, ml, pwd, ro))
            case Column(children, _, _) => return this.firstTextInputIn(children)
            case Row(children, _, _) => return this.firstTextInputIn(children)
            case ScrollView(children, _, _) => return this.firstTextInputIn(children)
            case _ => return None
        }
    }

    private func firstTextInputIn(children: Array<Element>): Option<(String, Int32, Bool, Bool)> {
        for (c in children) {
            match (this.firstTextInputSpec(c)) {
                case Some(v) => return Some(v)
                case None => ()
            }
        }
        return None
    }

    /* 首个输入框的 maxLength（0=不限） */
    public func textInputMaxLength(): Int32 {
        match (this.firstTextInputSpec(this.view())) {
            case Some((_, ml, _, _)) => return ml
            case None => return 0
        }
    }

    /* 首个输入框是否只读 */
    public func textInputIsReadOnly(): Bool {
        match (this.firstTextInputSpec(this.view())) {
            case Some((_, _, _, ro)) => return ro
            case None => return false
        }
    }

    /* 首个输入框是否为密码框 */
    public func textInputIsPassword(): Bool {
        match (this.firstTextInputSpec(this.view())) {
            case Some((_, _, pwd, _)) => return pwd
            case None => return false
        }
    }

    public func textInputText(): String {
        return this.typedText()
    }

    /* 以「像用户键入」的方式插入文本（走 maxLength 限长与清选区逻辑） */
    public func insertTextInput(text: String): Unit {
        this.insertText(text)
    }

    public func setTextInputText(text: String) {
        this.typed.clear()
        for (r in text.runes()) {
            this.typed.add(String(r))
        }
        this.caret = Int32(this.typed.size)
        this.anchor = this.caret
        this.scrollLine = 0
        this.requestRedraw()
    }

    func typedPrefix(n: Int32): String {
        var s = ""
        var i: Int32 = 0
        for (ch in this.typed) {
            if (i >= n) { break }
            s = s + ch
            i++
        }
        return s
    }


    func deleteBackward(): Unit {
        if (this.caret != this.anchor) {
            this.removeSelection()
            return
        }
        if (this.caret <= 0) { return }
        let n = ArrayList<String>()
        let del = this.caret - 1
        var i: Int32 = 0
        for (ch in this.typed) {
            if (i != del) { n.add(ch) }
            i++
        }
        this.typed = n
        this.caret--
        this.anchor = this.caret
    }


    func removeSelection(): Unit {
        let a = if (this.anchor < this.caret) { this.anchor } else { this.caret }
        let b = if (this.anchor < this.caret) { this.caret } else { this.anchor }
        if (a == b) { return }
        let n = ArrayList<String>()
        var i: Int32 = 0
        for (ch in this.typed) {
            if (i < a || i >= b) { n.add(ch) }
            i++
        }
        this.typed = n
        this.caret = a
        this.anchor = a
    }


    func replaceSelectionWith(s: String): Unit {
        this.removeSelection()
        let n = ArrayList<String>()
        var inserted = false
        var i: Int32 = 0
        for (ch in this.typed) {
            if (!inserted && i == this.caret) {
                n.add(s)
                inserted = true
            }
            n.add(ch)
            i++
        }
        if (!inserted) { n.add(s) }
        this.typed = n
        this.caret++
        this.anchor = this.caret
    }


    func moveCaretLine(dir: Int32, wider: Bool): Unit {
        let lines = this.inputLines(264.0)
        let src = this.caretLine(lines)
        let cl = src + dir
        if (cl < 0 || cl >= Int32(lines.size)) { return }
        let ln = lines[Int64(cl)]
        let col = this.caret - lines[Int64(src)].start
        var target = ln.start + col
        if (target > ln.start + Int32(ln.text.size)) { target = ln.start + Int32(ln.text.size) }
        this.caret = target
        if (!wider) { this.anchor = target }
        this.ensureCaretVisible()
        this.requestRedraw()
    }


    func moveCaret(delta: Int32, wider: Bool): Unit {
        var c = this.caret + delta
        if (c < 0) { c = 0 }
        if (Int64(c) > this.typed.size) { c = Int32(this.typed.size) }
        this.caret = c
        if (!wider) { this.anchor = c }
        this.requestRedraw()
    }



    func joinChars(chars: ArrayList<String>): String {
        var s = ""
        for (c in chars) { s = s + c }
        return s
    }


    func substring(from: Int32, to: Int32): String {
        var s = ""
        var i: Int32 = 0
        for (ch in this.typed) {
            if (i >= to) { break }
            if (i >= from) { s = s + ch }
            i++
        }
        return s
    }

    /* 视觉行：显式换行 + 按宽度折行（像素宽度，DIP） */

    func inputLines(wrapW: Float64): ArrayList<InputLine> {
        let lines = ArrayList<InputLine>()
        var cur = ArrayList<String>()
        var w = 0.0
        var start: Int32 = 0
        var i: Int32 = 0
        for (ch in this.typed) {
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


    func caretLine(lines: ArrayList<InputLine>): Int32 {
        var idx: Int32 = 0
        var i: Int32 = 0
        for (ln in lines) {
            if (this.caret >= ln.start) { idx = i }
            i++
        }
        return idx
    }


    func ensureCaretVisible(): Unit {
        let lines = this.inputLines(264.0)
        let cl = this.caretLine(lines)
        if (cl < this.scrollLine) { this.scrollLine = cl }
        if (cl > this.scrollLine + 2) { this.scrollLine = cl - 2 }
        if (this.scrollLine < 0) { this.scrollLine = 0 }
    }

    /* 把文本按显示宽度截断（用于预编辑串不越出输入框右边界）。 */

    func fitText(s: String, px: Float64, maxW: Float64): String {
        if (maxW <= 0.0) { return "" }
        if (textWidth(s, px) <= maxW) { return s }
        var out = ""
        var w: Float64 = 0.0
        for (r in s.runes()) {
            let rs = String(r)
            let rw = textWidth(rs, px)
            if (w + rw > maxW) { break }
            out += rs
            w += rw
        }
        return out
    }

    /* ---- 剪贴板 / 撤销重做 / 双击选词 / 光标闪烁 ---- */


    func nowMs(): Int64 {
        return DateTime.now().toUnixTimeStamp().toMilliseconds()
    }

    /* 改动前压快照；重做栈随之失效。最多保留 100 步，防止长文本编辑吃内存。 */

    func snapshot(): Unit {
        let copy = ArrayList<String>()
        for (ch in this.typed) {
            copy.add(ch)
        }
        this.undoStack.add(EditState(copy, this.caret, this.anchor))
        if (this.undoStack.size > 100) {
            this.undoStack.remove(at: 0)
        }
        this.redoStack.clear()
    }


    func applyState(s: EditState): Unit {
        let copy = ArrayList<String>()
        for (ch in s.chars) {
            copy.add(ch)
        }
        this.typed = copy
        this.caret = s.caret
        this.anchor = s.anchor
        this.ensureCaretVisible()
        this.requestRedraw()
    }


    func undo(): Unit {
        if (this.undoStack.isEmpty()) {
            println("[undo] empty")
            return
        }
        let copy = ArrayList<String>()
        for (ch in this.typed) {
            copy.add(ch)
        }
        this.redoStack.add(EditState(copy, this.caret, this.anchor))
        let s = this.undoStack.remove(at: this.undoStack.size - 1)
        this.applyState(s)
        println("[undo] len=${this.typed.size} caret=${this.caret}")
    }


    func redo(): Unit {
        if (this.redoStack.isEmpty()) {
            println("[redo] empty")
            return
        }
        let copy = ArrayList<String>()
        for (ch in this.typed) {
            copy.add(ch)
        }
        this.undoStack.add(EditState(copy, this.caret, this.anchor))
        let s = this.redoStack.remove(at: this.redoStack.size - 1)
        this.applyState(s)
        println("[redo] len=${this.typed.size} caret=${this.caret}")
    }


    func selectedText(): String {
        let a = if (this.anchor < this.caret) { this.anchor } else { this.caret }
        let b = if (this.anchor < this.caret) { this.caret } else { this.anchor }
        var s = ""
        var i: Int32 = 0
        for (ch in this.typed) {
            if (i >= a && i < b) {
                s = s + ch
            }
            i++
        }
        return s
    }


    func copySelection(): Unit {
        let s = this.selectedText()
        if (s.isEmpty()) {
            println("[clipboard] copy skipped (no selection)")
            return
        }
        let st = setClipboardText(s)
        println("[clipboard] copy len=${s.size} st=${st}")
    }


    func cutSelection(): Unit {
        if (this.caret == this.anchor) {
            println("[clipboard] cut skipped (no selection)")
            return
        }
        this.copySelection()
        this.snapshot()
        this.removeSelection()
        this.requestRedraw()
        println("[clipboard] cut done len=${this.typed.size} caret=${this.caret}")
    }


    func paste(): Unit {
        let s = clipboardText()
        if (s.isEmpty()) {
            println("[clipboard] paste empty")
            return
        }
        this.snapshot()
        this.insertText(s)
        this.requestRedraw()
        println("[clipboard] paste len=${s.size} now=${this.typed.size} caret=${this.caret}")
    }


    func isWordChar(ch: String): Bool {
        if (ch.isEmpty()) {
            return false
        }
        let b = ch[0]
        if (b >= 0x80) { return true }               /* 非 ASCII：中文等按整字成词 */
        if (b <= 0x20) { return false }              /* 空白/控制字符 */
        if (b >= 0x30 && b <= 0x39) { return true }  /* 0-9 */
        if (b >= 0x41 && b <= 0x5A) { return true }  /* A-Z */
        if (b >= 0x61 && b <= 0x7A) { return true }  /* a-z */
        return b == 0x5F                             /* _ */
    }

    /* 双击选词：先按位置定位光标，再向两侧扩展到词边界 */

    func selectWordAt(nodeX: Int32, nodeY: Int32, x: Float32, y: Float32): Unit {
        this.setCaretAt(nodeX, nodeY, x, y)
        let n: Int32 = Int32(this.typed.size)
        if (n == 0) {
            return
        }
        var i = this.caret
        if (i >= n) { i = n - 1 }
        if (i < 0) { i = 0 }
        if (!this.isWordChar(this.typed[Int64(i)])) {
            this.anchor = i
            this.caret = i + 1
            this.requestRedraw()
            return
        }
        var a = i
        while (a > 0 && this.isWordChar(this.typed[Int64(a - 1)])) {
            a--
        }
        var b = i + 1
        while (b < n && this.isWordChar(this.typed[Int64(b)])) {
            b++
        }
        this.anchor = a
        this.caret = b
        println("[select] word [${a}, ${b}) = ${this.selectedText()}")
        this.requestRedraw()
    }

    /* 光标闪烁：只在输入框有焦点时切换；用局部重绘而不是整帧重画 */

    func blinkLoop(): Unit {
        while (!this.closed.load()) {
            sleep(Duration.millisecond * 530)
            if (this.closed.load()) {
                break
            }
            if (this.focusIsInput()) {
                this.caretOn = !this.caretOn
                let (rx, ry, rw, rh) = this.inputRectDip()
                if (rw > 0.0 && rh > 0.0) {
                    this.requestRedrawRect(rx, ry, rw, rh)
                } else {
                    this.requestRedraw()
                }
            } else if (!this.caretOn) {
                this.caretOn = true
            }
        }
    }

    /* 输入框在 DIP 坐标下的矩形（光标闪烁的重绘范围） */

    func inputRectDip(): (Float32, Float32, Float32, Float32) {
        let nodes = ArrayList<LayoutNode>()
        this.sizeLock.lock()
        let (w2, s2) = try { (this.renderW, this.renderScale) } finally { this.sizeLock.unlock() }
        let logicalW = if (s2 > 0.0) { Float64(w2) / Float64(s2) } else { Float64(w2) }
        layoutTreeWithScroll(this.view(), 24, 24, logicalW, nodes, this.scrollProvider())
        for (n in nodes) {
            if (n.kind == 3) {
                return (Float32(n.x), Float32(n.y), Float32(n.width), Float32(n.height))
            }
        }
        return (0.0, 0.0, 0.0, 0.0)
    }


    private func inputMaxLength(): Int32 {
        for (n in this.layoutCache) {
            if (n.kind == 3) {
                return n.maxLength
            }
        }
        return 0
    }

    func insertText(text: String): Unit {
        /* 逐字符插入（每个元素一个字符），这样 caret/anchor 是「字符下标」，
         * 粘贴多字文本时不会把整串塞进一个元素导致后续删除/选择错位。 */
        this.removeSelection()
        /* 按 maxLength 截断待插入文本（0 表示不限） */
        var incoming = text
        if (this.inputMaxLength() > 0) {
            let maxLength = this.inputMaxLength()
            let room = maxLength - Int32(this.typed.size)
            if (room <= 0) {
                return
            }
            let rs = ArrayList<Rune>()
            for (r in text.runes()) {
                if (Int32(rs.size) >= room) { break }
                rs.add(r)
            }
            var cut = ""
            for (r in rs) { cut = cut + String(r) }
            incoming = cut
        }
        let n = ArrayList<String>()
        var cnt: Int32 = 0
        var inserted = false
        var i: Int32 = 0
        for (ch in this.typed) {
            if (!inserted && i == this.caret) {
                for (r in incoming.runes()) {
                    n.add(String(r))
                    cnt++
                }
                inserted = true
            }
            n.add(ch)
            i++
        }
        if (!inserted) {
            for (r in text.runes()) {
                n.add(String(r))
                cnt++
            }
        }
        this.typed = n
        this.caret = this.caret + cnt
        this.anchor = this.caret
        this.ensureCaretVisible()
    }

    /* 鼠标点输入框：按 y 定位视觉行，再按 x 找最近字符边界 */

    func setCaretAt(nodeX: Int32, nodeY: Int32, x: Float32, y: Float32): Unit {
        let innerW = 264.0
        let lineH = textHeight(16.0)
        let lines = this.inputLines(innerW)
        let rel = Float64(y - Float32(nodeY) - 6.0)
        var li: Int32 = if (rel <= 0.0) { 0 } else { Int32(rel / lineH) }
        if (li >= Int32(lines.size)) { li = Int32(lines.size) - 1 }
        li = li + this.scrollLine
        if (li >= Int32(lines.size)) { li = Int32(lines.size) - 1 }
        if (li < 0) { li = 0 }
        let ln = lines[Int64(li)]
        let local = Float64(x - Float32(nodeX) - 8.0)
        var best: Int32 = ln.start
        var bestD: Float64 = 1.0e18
        let cnt = Int32(ln.text.size)
        let cwChar = if (cnt > 0) { ln.width / Float64(cnt) } else { 0.0 }
        var i: Int32 = 0
        while (i < cnt) {
            let w = cwChar * Float64(i)
            let d = if (w < local) { local - w } else { w - local }
            if (d < bestD) { bestD = d; best = ln.start + i }
            i++
        }
        let dEnd = if (ln.width < local) { local - ln.width } else { ln.width - local }
        if (dEnd < bestD) { best = ln.start + Int32(ln.text.size) }
        this.caret = best
        this.anchor = best
        this.requestRedraw()
    }

    /* ---- 虚拟化列表 ---- */

    /* 列表可见区间：首行下标与末行下标（不含），绘制/命中/hitTest 都用同一套算法 */
}
