package cangwu.ui

import cangwu.core.*
import std.collection.*
import std.sync.*

extend App {
    func tableFirstRow(n: LayoutNode): Int32 {
        if (n.scroll < 0) { return 0 }
        let last = Int32(n.tableRows.size) - n.rows
        if (last < 0) { return 0 }
        return if (n.scroll > last) { last } else { n.scroll }
    }


    func ensureTableVisible(): Unit {
        let n = Int32(this.tableData.size)
        if (n <= 0) { return }
        if (this.tableSel >= n) { this.tableSel = n - 1 }
        if (this.tableSel < 0) { this.tableSel = 0 }
        let maxScroll: Int32 = if (n > this.tableVisible) { n - this.tableVisible } else { 0 }
        if (this.tableSel < this.tableScroll) { this.tableScroll = this.tableSel }
        if (this.tableSel >= this.tableScroll + this.tableVisible) { this.tableScroll = this.tableSel - this.tableVisible + 1 }
        if (this.tableScroll < 0) { this.tableScroll = 0 }
        if (this.tableScroll > maxScroll) { this.tableScroll = maxScroll }
    }


    func setTableSel(idx: Int32): Unit {
        let n = Int32(this.tableData.size)
        if (n <= 0) { return }
        var v = idx
        if (v < 0) { v = 0 }
        if (v >= n) { v = n - 1 }
        this.tableSel = v
        this.ensureTableVisible()
        println("[table] select idx=${this.tableSel} scroll=${this.tableScroll}")
        this.requestRedraw()
    }


    func moveTableSel(d: Int32): Unit {
        this.setTableSel(this.tableSel + d)
    }


    func focusIsTable(): Bool {
        let nodes = ArrayList<LayoutNode>()
        this.sizeLock.lock()
        let (w, s) = try { (this.renderW, this.renderScale) } finally { this.sizeLock.unlock() }
        layoutTreeWithScroll(this.view(), 24, 24, Float64(w) / Float64(s), nodes, this.scrollProvider())
        var k: Int32 = 0
        for (n in nodes) {
            if (this.isFocusableKind(n.kind)) {
                if (k == this.focusIdx) {
                    return n.kind == 9
                }
                k++
            }
        }
        return false
    }


    public func tableVisibleRange(): (Int32, Int32, Int32) {
        let total = Int32(this.tableData.size)
        var first = this.tableScroll
        if (first < 0) { first = 0 }
        var last = first + this.tableVisible
        if (last > total) { last = total }
        return (first, last, total)
    }

    /* ---- 下拉框（kind 10）---- */


    public func setTableData(headers: Array<String>, rows: Array<Array<String>>): Unit {
        this.tableHeaders = headers
        this.tableData = rows
        if (Int64(this.tableSel) >= Int64(rows.size)) {
            this.tableSel = if (rows.size > 0) { Int32(rows.size) - Int32(1) } else { Int32(0) }
        }
        this.tableScroll = 0
        this.ensureTableVisible()
        this.requestRedraw()
    }


    public func setTableVisibleRows(rows: Int32): Unit {
        this.tableVisible = if (rows > 0) { rows } else { Int32(1) }
        this.ensureTableVisible()
        this.requestRedraw()
    }


    public func tableSelection(): Int32 {
        return this.tableSel
    }


    public func setTableSelection(idx: Int32): Unit {
        this.setTableSel(idx)
    }


    /* 表格当前首行偏移（scroll 值） */
    public func tableScrollIndex(): Int32 {
        return this.tableScroll
    }

    public func tableRowCount(): Int32 {
        return Int32(this.tableData.size)
    }


    public func tableColumnCount(): Int32 {
        return Int32(this.tableHeaders.size)
    }


    public func tableCellAt(row: Int32, col: Int32): String {
        if (row < 0 || Int64(row) >= Int64(this.tableData.size)) { return "" }
        let r = this.tableData[Int64(row)]
        if (col < 0 || Int64(col) >= Int64(r.size)) { return "" }
        return r[Int64(col)]
    }

    /* ---- 下拉框 API ---- */

    /* 空数据时的占位文案（kind 9 无行数据时居中显示） */
    public func setTableEmptyText(text: String): Unit {
        this.tableEmptyText = text
        this.requestRedraw()
    }

    /* 把第 idx 行滚动到可见区中部，用于程序化定位 */
    public func scrollToTableRow(idx: Int32): Unit {
        if (idx < 0) { return }
        let half = this.tableVisible / 2
        var target = idx - half
        let maxOff = Int32(this.tableData.size) - this.tableVisible
        if (target < 0) { target = 0 }
        if (maxOff <= 0) { target = 0 } else if (target > maxOff) { target = maxOff }
        if (target != this.tableScroll) {
            this.tableScroll = target
            this.requestRedraw()
        }
    }
}
