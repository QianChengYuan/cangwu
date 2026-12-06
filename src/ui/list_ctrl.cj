package cangwu.ui

import cangwu.core.*
import std.collection.*
import std.sync.*

extend App {
    func listFirstRow(n: LayoutNode): Int32 {
        if (n.scroll < 0) { return 0 }
        let last = Int32(n.items.size) - n.rows
        if (last < 0) { return 0 }
        return if (n.scroll > last) { last } else { n.scroll }
    }

    /* 让选中行保持在可见区间内 */

    func ensureListVisible(): Unit {
        let n = Int32(this.listItems.size)
        if (n <= 0) { return }
        if (this.listSel >= n) { this.listSel = n - 1 }
        if (this.listSel < 0) { this.listSel = 0 }
        let maxScroll: Int32 = if (n > this.listRows) { n - this.listRows } else { 0 }
        if (this.listSel < this.listScroll) { this.listScroll = this.listSel }
        if (this.listSel >= this.listScroll + this.listRows) { this.listScroll = this.listSel - this.listRows + 1 }
        if (this.listScroll < 0) { this.listScroll = 0 }
        if (this.listScroll > maxScroll) { this.listScroll = maxScroll }
    }


    func setListSel(idx: Int32): Unit {
        let n = Int32(this.listItems.size)
        if (n <= 0) { return }
        var v = idx
        if (v < 0) { v = 0 }
        if (v >= n) { v = n - 1 }
        this.listSel = v
        this.ensureListVisible()
        println("[list] select idx=${this.listSel} scroll=${this.listScroll} item=${this.listItems[Int64(this.listSel)]}")
        this.requestRedraw()
    }


    func moveListSel(d: Int32): Unit {
        this.setListSel(this.listSel + d)
    }


    func onListItem(idx: Int32): Unit {
        this.setListSel(idx)
    }

    /* 列表键盘焦点：focusIdx 指向的节点是 kind==6 */

    func focusIsList(): Bool {
        let nodes = ArrayList<LayoutNode>()
        this.sizeLock.lock()
        let (w, s) = try { (this.renderW, this.renderScale) } finally { this.sizeLock.unlock() }
        layoutTreeWithScroll(this.view(), 24, 24, Float64(w) / Float64(s), nodes, this.scrollProvider())
        var k: Int32 = 0
        for (n in nodes) {
            if (this.isFocusableKind(n.kind)) {
                if (k == this.focusIdx) {
                    return n.kind == 6
                }
                k++
            }
        }
        return false
    }

    /* ---- 表格（kind 9）---- */


    public func listVisibleRange(): (Int32, Int32, Int32) {
        let first = this.listScroll
        let total = Int32(this.listItems.size)
        var last = first + this.listRows
        if (last > total) { last = total }
        return (first, last, total)
    }


    public func setListItems(items: Array<String>): Unit {
        this.listItems = ArrayList<String>()
        for (it in items) {
            this.listItems.add(it)
        }
        if (this.listSel >= Int32(this.listItems.size)) {
            this.listSel = if (this.listItems.isEmpty()) { -1 } else { Int32(this.listItems.size) - 1 }
        }
        this.ensureListVisible()
        this.requestRedraw()
    }


    public func setListRows(rows: Int32): Unit {
        this.listRows = if (rows < 1) { 1 } else { rows }
        this.ensureListVisible()
        this.requestRedraw()
    }

    /* 选中第 idx 行（越界自动夹到 [0, n-1]），并保证该行可见 */

    public func setListSelection(idx: Int32): Unit {
        this.setListSel(idx)
    }


    public func listSelection(): Int32 {
        return this.listSel
    }


    public func listScrollIndex(): Int32 {
        return this.listScroll
    }


    public func listRowCount(): Int32 {
        return this.listRows
    }


    public func listItemCount(): Int32 {
        return Int32(this.listItems.size)
    }

    /* 列表数据快照与原样文本：供 setView 里的 listView(...) 直接使用 */

    public func listItemsView(): Array<String> {
        return this.listItems.toArray()
    }


    public func listTextAt(idx: Int32): String {
        if (idx < 0 || idx >= Int32(this.listItems.size)) {
            return ""
        }
        return this.listItems[Int64(idx)]
    }

    /* 请求重绘：投递 Redraw 事件（任意线程），C UI 线程处理时回调 render */
}
