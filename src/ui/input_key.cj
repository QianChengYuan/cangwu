package cangwu.ui

import cangwu.core.*
import std.collection.*
import std.sync.*

extend App {
    func handleShortcut(vk: Int32, flags: UInt32): Unit {
        let shift = (flags & 0x1) != 0
        let ctrl = (flags & 0x2) != 0
        /* Ctrl+Q / Ctrl+W：必须有纯键盘的退出路径。
         * WSLg 等无窗口管理器的 X 会话没有标题栏关闭按钮，只能靠快捷键关窗口；
         * Win32 侧行为不变（有标题栏时仍可点关闭）。 */
        if (ctrl && (vk == 81 || vk == 87)) {
            this.close()
            return
        }
        if (this.focusIsTextArea()) {
            /* 多行区：Enter 插入换行而不是提交 */
            if (ctrl && vk == 67) { this.taCopy(); return }
            if (ctrl && vk == 88) { this.taCut(); return }
            if (ctrl && vk == 86) { this.taPaste(); return }
            if (ctrl && vk == 90) { this.taUndoStep(); return }
            if (ctrl && vk == 89) { this.taRedoStep(); return }
            if (vk == 13) {
                this.taSnapshot()
                this.taInsertText("\n")
                this.requestRedraw()
                return
            }
            if (vk == 38) { this.taMoveLine(-1, shift); return }
            if (vk == 40) { this.taMoveLine(1, shift); return }
            if (vk == 37) { this.taMoveChar(-1, shift); return }
            if (vk == 39) { this.taMoveChar(1, shift); return }
            if (vk == 36) { this.taLineEdge(false, shift); return }
            if (vk == 35) { this.taLineEdge(true, shift); return }
            if (vk == 33) { this.taMoveLine(-this.taRows, shift); return }
            if (vk == 34) { this.taMoveLine(this.taRows, shift); return }
            if (vk == 65 && ctrl) {
                this.taAnchor = 0
                this.taCaret = Int32(this.taChars.size)
                this.taEnsureVisible()
                this.requestRedraw()
                return
            }
        }
        if (this.focusIsInput()) {
            let ro = this.focusedInputReadOnly()
            /* 剪贴板与撤销重做：X11 与 Win32 的 VK 值一致（C/X/V/Z/Y/A）；只读时只允许复制 */
            if (ctrl && vk == 67) { this.copySelection(); return }
            if (!ro) {
                if (ctrl && vk == 88) { this.cutSelection(); return }
                if (ctrl && vk == 86) { this.paste(); return }
                if (ctrl && vk == 90) { this.undo(); return }
                if (ctrl && vk == 89) { this.redo(); return }
                if (vk == 13) {
                    this.snapshot()
                    this.insertText("\n")
                    this.requestRedraw()
                    return
                }
            }
            if (vk == 38) { this.moveCaretLine(-1, shift); return }
            if (vk == 40) { this.moveCaretLine(1, shift); return }
            if (vk == 37) { this.moveCaret(-1, shift); return }
            if (vk == 39) { this.moveCaret(1, shift); return }
            if (vk == 36) { this.moveCaret(Int32(-this.typed.size), shift); return }
            if (vk == 35) { this.moveCaret(Int32(this.typed.size), shift); return }
            if (vk == 65 && ctrl) { this.anchor = 0; this.caret = Int32(this.typed.size); this.requestRedraw(); return }
        }
        if (this.focusIsList()) {
            if (vk == 38) { this.moveListSel(-1); return }
            if (vk == 40) { this.moveListSel(1); return }
            if (vk == 33) { this.moveListSel(-this.listRows); return }
            if (vk == 34) { this.moveListSel(this.listRows); return }
            if (vk == 36) { this.setListSel(0); return }
            if (vk == 35) { this.setListSel(Int32(this.listItems.size) - 1); return }
            if (vk == 13) {
                if (this.listSel >= 0 && this.listSel < Int32(this.listItems.size)) {
                    println("[list] activate idx=${this.listSel} item=${this.listItems[Int64(this.listSel)]}")
                }
                return
            }
        }
        if (this.focusIsTable()) {
            if (vk == 38) { this.moveTableSel(-1); return }
            if (vk == 40) { this.moveTableSel(1); return }
            if (vk == 33) { this.moveTableSel(-this.tableVisible); return }
            if (vk == 34) { this.moveTableSel(this.tableVisible); return }
            if (vk == 36) { this.setTableSel(0); return }
            if (vk == 35) { this.setTableSel(Int32(this.tableData.size) - 1); return }
            if (vk == 13) {
                println("[table] activate idx=${this.tableSel}")
                return
            }
        }
        if (this.focusIsSelect()) {
            if (vk == 38 || vk == 40) {
                let d10: Int32 = if (vk == 38) { -1 } else { 1 }
                this.moveSelect(d10)
                return
            }
            if (vk == 13 || vk == 32) {
                this.selectOpen = !this.selectOpen
                println("[select] expanded=${this.selectOpen} idx=${this.selectSel}")
                this.requestRedraw()
                return
            }
            if (vk == 27 && this.selectOpen) {
                this.selectOpen = false
                this.requestRedraw()
                return
            }
        }
        if (this.focusIsSlider()) {
            if (vk == 37 || vk == 39) {
                this.adjustFocusedSlider(if (vk == 39) { 1 } else { -1 })
                return
            }
        }
        if (vk == 9) {
            this.focusNext()
        } else if (vk == 13) {
            this.activateFocus()
        } else if (vk == 37 || vk == 39) {
            let d: Float64 = if (vk == 39) { 0.05 } else { -0.05 }
            var v = this.ratio + d
            if (v < 0.0) { v = 0.0 }
            if (v > 1.0) { v = 1.0 }
            this.onSlide(v)
            this.requestRedraw()
        } else if (vk == 13 || vk == 32) {
            this.activateFocus()
        } else if (vk == 27) {
            this.focusIdx = -1
            this.anchor = this.caret
            println("[focus] cleared")
            this.requestRedraw()
        }
    }


    func isFocusableKind(k: Int32): Bool {
        return k == 1 || k == 3 || k == 4 || k == 5 || k == 6 || k == 7 || k == 9 || k == 10 || k == 11
    }


    func focusableIndex(nodes: ArrayList<LayoutNode>, nodeIdx: Int32): Int32 {
        var i: Int32 = 0
        var k: Int32 = 0
        for (n in nodes) {
            if (this.isFocusableKind(n.kind)) {
                if (i == nodeIdx) {
                    return k
                }
                k++
            }
            i++
        }
        return -1
    }


    func focusIsInput(): Bool {
        let nodes = ArrayList<LayoutNode>()
        this.sizeLock.lock()
        let (w, s) = try { (this.renderW, this.renderScale) } finally { this.sizeLock.unlock() }
        layoutTreeWithScroll(this.view(), 24, 24, Float64(w) / Float64(s), nodes, this.scrollProvider())
        var i: Int32 = 0
        var k: Int32 = 0
        for (n in nodes) {
            if (this.isFocusableKind(n.kind)) {
                if (k == this.focusIdx) {
                    return n.kind == 3
                }
                k++
            }
        }
        return false
    }


    func buttonCount(): Int32 {
        let nodes = ArrayList<LayoutNode>()
        this.sizeLock.lock()
        let (w, s) = try { (this.renderW, this.renderScale) } finally { this.sizeLock.unlock() }
        layoutTreeWithScroll(this.view(), 24, 24, Float64(w) / Float64(s), nodes, this.scrollProvider())
        var c: Int32 = 0
        var i: Int32 = 0
        for (n in nodes) {
            if (this.isFocusableKind(n.kind)) { c++ }
        }
        return c
    }


    func focusNext(): Unit {
        let total = this.buttonCount()
        if (total <= 0) { return }
        this.focusIdx = (this.focusIdx + 1) % total
        println("[focus] control #${this.focusIdx}")
        this.requestRedraw()
    }


    func activateFocus(): Unit {
        if (this.focusIdx < 0) { return }
        let nodes = ArrayList<LayoutNode>()
        this.sizeLock.lock()
        let (w, s) = try { (this.renderW, this.renderScale) } finally { this.sizeLock.unlock() }
        layoutTreeWithScroll(this.view(), 24, 24, Float64(w) / Float64(s), nodes, this.scrollProvider())
        var idx: Int32 = 0
        var i: Int32 = 0
        for (n in nodes) {
            if (n.kind == 1 || n.kind == 3 || n.kind == 4) {
                if (idx == this.focusIdx) {
                    if (n.kind == 4) {
                        this.onCheckChange(!this.checked)
                        this.requestRedrawRect(Float32(n.x), Float32(n.y), Float32(n.width), Float32(n.height))
                    } else {
                        match (n.onClick) {
                            case Some(f) => f()
                            case None => ()
                        }
                    }
                }
                idx++
            }
        }
    }

}
