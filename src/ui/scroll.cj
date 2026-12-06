package cangwu.ui

import cangwu.core.*
import std.collection.*
import std.env.getVariable
import std.sync.*

extend App {
    func barGeometry(n: LayoutNode): (Int32, Int32, Int32, Int32, Int32) {
        var total: Int32 = 0
        var view: Int32 = 0
        var off: Int32 = 0
        match (n.kind) {
            case 9 =>
                total = Int32(this.tableData.size) + 1     /* 含表头行 */
                view = this.tableVisible + 1
                off = this.tableScroll
            case 6 =>
                total = Int32(this.listItems.size)
                view = this.listRows
                off = this.listScroll
            case 7 =>
                total = Int32(this.taLines(this.taWrapWidth()).size)
                view = if (this.taRows > 0) { this.taRows } else { 1 }
                off = this.taScroll
            case 8 =>
                total = Int32(n.sel)
                view = n.height
                off = this.scrollY
            case _ => return (0, 0, 0, 0, 0)
        }
        if (total <= view || view <= 0) {
            return (0, 0, 0, 0, 0)
        }
        let trackTop = n.y + 2
        let trackH = n.height - 4
        if (trackH <= 0) {
            return (0, 0, 0, 0, 0)
        }
        var thumbH = trackH * view / total
        if (thumbH < 18) { thumbH = 18 }
        if (thumbH > trackH) { thumbH = trackH }
        let travel = trackH - thumbH
        let maxOff = total - view
        let thumbTop = trackTop + (if (travel > 0) { travel * off / maxOff } else { 0 })
        return (maxOff, trackTop, trackH, thumbH, thumbTop)
    }

    /* 指针是否落在右侧滚动条热区（10 DIP 宽） */

    func barAt(n: LayoutNode, x: Float32, y: Float32): Bool {
        if (n.kind != 6 && n.kind != 7 && n.kind != 8 && n.kind != 9) {
            return false
        }
        let hit = x >= Float32(n.x + n.width - 10) && x <= Float32(n.x + n.width) &&
            y >= Float32(n.y) && y <= Float32(n.y + n.height)
        if (getVariable("CW_DEBUG_BAR") == Some("1")) {
            println("[bar-debug] kind=${n.kind} rect=${n.x},${n.y} ${n.width}x${n.height} point=${x},${y} hit=${hit}")
        }
        return hit
    }

    /* 按指针 y 反算偏移并应用（拖动中持续调用） */

    func applyBar(kind: Int32, y: Int32): Unit {
        let nodes = ArrayList<LayoutNode>()
        this.sizeLock.lock()
        let (w, s) = try { (this.renderW, this.renderScale) } finally { this.sizeLock.unlock() }
        layoutTreeWithScroll(this.view(), 24, 24, Float64(w) / Float64(s), nodes, this.scrollProvider())
        for (n in nodes) {
            if (n.kind == kind) {
                let (maxOff, trackTop, trackH, thumbH, _) = this.barGeometry(n)
                let travel = trackH - thumbH
                if (maxOff <= 0 || travel <= 0) {
                    return
                }
                var top = y - this.barGrab
                if (top < trackTop) { top = trackTop }
                if (top > trackTop + travel) { top = trackTop + travel }
                var v = (top - trackTop) * maxOff / travel
                if (v < 0) { v = 0 }
                if (v > maxOff) { v = maxOff }
                match (kind) {
                    case 9 =>
                        if (this.tableScroll != v) {
                            this.tableScroll = v
                            println("[bar] table first=${v} of ${maxOff}")
                            this.requestRedraw()
                        }
                    case 6 =>
                        if (this.listScroll != v) {
                            this.listScroll = v
                            println("[bar] list first=${v} of ${maxOff}")
                            this.requestRedraw()
                        }
                    case 7 =>
                        if (this.taScroll != v) {
                            this.taScroll = v
                            println("[bar] textarea line=${v} of ${maxOff}")
                            this.requestRedraw()
                        }
                    case 8 =>
                        this.setScrollOffset(v)
                    case _ => ()
                }
                return
            }
        }
    }


    func scrollNodeAt(x: Float32, y: Float32): Int32 {
        let nodes = ArrayList<LayoutNode>()
        this.sizeLock.lock()
        let (w, s) = try { (this.renderW, this.renderScale) } finally { this.sizeLock.unlock() }
        if (w <= 0) { return -1 }
        layoutTreeWithScroll(this.view(), 24, 24, Float64(w) / Float64(s), nodes, this.scrollProvider())
        var i: Int32 = 0
        for (n in nodes) {
            if (n.kind == 8 && Float64(x) >= Float64(n.x) && Float64(x) <= Float64(n.x + n.width) &&
                Float64(y) >= Float64(n.y) && Float64(y) <= Float64(n.y + n.height)) {
                return i
            }
            i++
        }
        return -1
    }

    /* 内容高写在内核节点的 sel 上（见 core.cj 的 ScrollView 布局） */

    func scrollMetrics(): (Int32, Int32) {
        let nodes = ArrayList<LayoutNode>()
        this.sizeLock.lock()
        let (w, s) = try { (this.renderW, this.renderScale) } finally { this.sizeLock.unlock() }
        if (w <= 0) { return (0, 0) }
        layoutTreeWithScroll(this.view(), 24, 24, Float64(w) / Float64(s), nodes, this.scrollProvider())
        for (n in nodes) {
            if (n.kind == 8) { return (n.sel, n.height) }
        }
        return (0, 0)
    }


    public func scrollMax(): Int32 {
        let (content, viewport) = this.scrollMetrics()
        return if (content > viewport) { content - viewport } else { 0 }
    }


    public func scrollOffset(): Int32 {
        return this.scrollY
    }


    public func scrollContentHeight(): Int32 {
        let (content, _) = this.scrollMetrics()
        return content
    }


    public func scrollViewportHeight(): Int32 {
        let (_, viewport) = this.scrollMetrics()
        return viewport
    }

    /* 设置滚动偏移（DIP），自动夹到 [0, content-viewport] */

    public func setScrollOffset(v: Int32): Unit {
        var off = v
        if (off < 0) { off = 0 }
        let maxOff = this.scrollMax()
        if (off > maxOff) { off = maxOff }
        if (off != this.scrollY) {
            this.scrollY = off
            this.requestRedraw()
        }
    }

    /* 多行区键盘焦点：focusIdx 指向的节点是 kind==7 */

    func scrollProvider(): (Int32, Int32) -> Int32 {
        return { k: Int32, st: Int32 =>
            match (k) {
                case 6 => this.listScroll
                case 8 => this.scrollY
                case 9 => this.tableScroll
                case _ => st
            }
        }
    }

    /* 渲染：背景渐变 + 元素树（文本/按钮）；只允许渲染线程调用 */
}
