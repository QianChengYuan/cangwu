package cangwu.ui

import cangwu.core.*
import cangwu.ffi.*
import std.collection.*
import std.sync.*

extend App {
    func focusIsSelect(): Bool {
        let nodes = ArrayList<LayoutNode>()
        this.sizeLock.lock()
        let (w, s) = try { (this.renderW, this.renderScale) } finally { this.sizeLock.unlock() }
        layoutTreeWithScroll(this.view(), 24, 24, Float64(w) / Float64(s), nodes, this.scrollProvider())
        var k: Int32 = 0
        for (n in nodes) {
            if (this.isFocusableKind(n.kind)) {
                if (k == this.focusIdx) {
                    return n.kind == 10
                }
                k++
            }
        }
        return false
    }


    func selectOptionAt(x: Float32, y: Float32): Int32 {
        if (!this.selectOpen) { return -1 }
        if (x < this.selPopupX || x > this.selPopupX + this.selPopupW) { return -1 }
        let row = Int32((Float64(y) - Float64(this.selPopupY)) / 24.0)
        if (row < 0) { return -1 }
        if (Int64(row) >= Int64(this.selectOptions.size)) { return -1 }
        return row
    }


    func notifySelect(idx: Int32): Unit {
        match (this.selectOnSelect) {
            case Some(f) => f(idx)
            case None => ()
        }
    }


    func setSelectIdx(idx: Int32): Unit {
        let n = Int32(this.selectOptions.size)
        if (n <= 0) { return }
        var v = idx
        if (v < 0) { v = 0 }
        if (v >= n) { v = n - 1 }
        this.selectSel = v
        this.selectOpen = false
        println("[select] choose idx=${v} value=${this.selectOptions[Int64(v)]}")
        this.notifySelect(v)
        this.requestRedraw()
    }


    func moveSelect(d: Int32): Unit {
        let n = Int32(this.selectOptions.size)
        if (n <= 0) { return }
        var v = this.selectSel + d
        if (v < 0) { v = 0 }
        if (v >= n) { v = n - 1 }
        this.selectSel = v
        this.selectOpen = true
        println("[select] move idx=${v} value=${this.selectOptions[Int64(v)]}")
        this.notifySelect(v)
        this.requestRedraw()
    }

    /* 候选列表画在所有节点之上，避免被后续节点覆盖 */

    func drawSelectPopup(fb: FrameBuffer, s: Float32): Unit {
        if (!this.selectOpen) { return }
        if (this.selectOptions.size == 0) { return }
        let x = Int32(Float64(this.selPopupX) * Float64(s) + 0.5)
        let y = Int32(Float64(this.selPopupY) * Float64(s) + 0.5)
        let w = Int32(Float64(this.selPopupW) * Float64(s) + 0.5)
        let rowH = Int32(24.0 * Float64(s) + 0.5)
        let h = rowH * Int32(this.selectOptions.size)
        fb.fillRect(x, y, w, h, this.theme.popupBg)
        fb.fillRect(x, y, w, Int32(1.0 * Float64(s)), this.theme.border)
        var i: Int32 = 0
        for (o in this.selectOptions) {
            let ry = y + i * rowH
            if (i == this.selectSel) {
                fb.fillRect(x + 1, ry, w - 2, rowH, this.theme.selection)
            }
            let ty = ry + (rowH - Int32(textHeight(16.0) * Float64(s) + 0.5)) / 2
            let fit = this.fitText(o, 16.0, Float64(this.selPopupW) - 20.0)
            fb.text(x + Int32(10.0 * Float64(s)), ty, Int32(16.0 * Float64(s) + 0.5), fit, this.theme.textStrong)
            i++
        }
    }

    /* 当前列表的可视区间（供 --list-test 与冒烟断言使用） */

    public func setSelectOptions(options: Array<String>): Unit {
        this.selectOptions = options
        if (Int64(this.selectSel) >= Int64(options.size)) { this.selectSel = 0 }
        this.requestRedraw()
    }


    public func selectIndex(): Int32 {
        return this.selectSel
    }


    public func setSelectIndex(idx: Int32): Unit {
        this.setSelectIdx(idx)
    }


    public func selectValue(): String {
        if (this.selectSel >= 0 && Int64(this.selectSel) < Int64(this.selectOptions.size)) {
            return this.selectOptions[Int64(this.selectSel)]
        }
        return ""
    }


    public func setSelectExpanded(v: Bool): Unit {
        this.selectOpen = v
        this.requestRedraw()
    }


    public func selectIsExpanded(): Bool {
        return this.selectOpen
    }

    /* ---- 多行区公开 API（供示例与 --textarea-test 使用）---- */

}
