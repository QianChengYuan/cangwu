package cangwu.ui

import cangwu.core.*
import cangwu.ffi.*
import std.collection.*
import std.env.getVariable
import std.sync.*

extend App {
    func onNativeEvent(e: CwEvent): Unit {
        match (EventKind.fromRaw(e.kind)) {
            case WindowClose => this.closed.store(true)
            case WindowResize => this.onResize(e)
            case PointerButton =>
                let (x, y) = (e.fx, e.fy)
                this.pressedX = x
                this.pressedY = y
                if (this.selectOpen) {
                    let chosen = this.selectOptionAt(x, y)
                    if (chosen >= 0) {
                        this.setSelectIdx(chosen)
                        this.pressedIdx = -1
                        return
                    }
                }
                this.pressedIdx = this.hitTest(x, y)
                if (this.pressedIdx >= 0) {
                    let nodes = ArrayList<LayoutNode>()
                    this.sizeLock.lock()
                    let (w, s) = try { (this.renderW, this.renderScale) } finally { this.sizeLock.unlock() }
                    layoutTreeWithScroll(this.view(), 24, 24, Float64(w) / Float64(s), nodes, this.scrollProvider())
                    if (Int64(this.pressedIdx) < nodes.size && (nodes[Int64(this.pressedIdx)].kind == 3 || nodes[Int64(this.pressedIdx)].kind == 4 || nodes[Int64(this.pressedIdx)].kind == 5 || nodes[Int64(this.pressedIdx)].kind == 6 || nodes[Int64(this.pressedIdx)].kind == 7 || nodes[Int64(this.pressedIdx)].kind == 9 || nodes[Int64(this.pressedIdx)].kind == 10 || nodes[Int64(this.pressedIdx)].kind == 11)) {
                        let node = nodes[Int64(this.pressedIdx)]
                        /* 滚动条优先：落在右侧竖条上就开始拖动，不触发选中/聚焦 */
                        if (this.barAt(node, x, y)) {
                            let (maxOff, _, _, thumbH, thumbTop) = this.barGeometry(node)
                            if (maxOff > 0) {
                                if (y >= Float32(thumbTop) && y <= Float32(thumbTop + thumbH)) {
                                    this.barGrab = Int32(y) - thumbTop
                                } else {
                                    this.barGrab = thumbH / 2
                                    this.applyBar(node.kind, Int32(y))
                                }
                                this.barDragging = true
                                this.barKind = node.kind
                                this.pressedIdx = -1
                                return
                            }
                        }
                        this.focusIdx = this.focusableIndex(nodes, this.pressedIdx)
                        println("[focus] control #${this.focusIdx} kind=${node.kind}")
                        if (node.kind == 6) {
                            /* 列表只在这里拿焦点；具体选中行由 PointerButtonUp 的 dispatchClick 处理 */
                        }
                        if (node.kind == 7) {
                            /* 多行区：按下即定位光标（选择由 Shift+方向键扩展） */
                            this.taSetCaretAt(node.x, node.y, x, y)
                        }
                        if (node.kind == 3) {
                            /* 双击（400ms 内、位移 < 6 DIP）选中整词，否则只定位光标 */
                            let now = this.nowMs()
                            let dbl = (now - this.lastClickMs) <= 400 &&
                                (if (x > this.lastClickX) { x - this.lastClickX } else { this.lastClickX - x }) < 6.0 &&
                                (if (y > this.lastClickY) { y - this.lastClickY } else { this.lastClickY - y }) < 6.0
                            this.lastClickMs = now
                            this.lastClickX = x
                            this.lastClickY = y
                            if (dbl) {
                                this.selectWordAt(node.x, node.y, x, y)
                            } else {
                                this.setCaretAt(node.x, node.y, x, y)
                            }
                        }
                        this.requestRedraw()
                    }
                }
                println("[pointer] down at (${x}, ${y}) hit=${this.pressedIdx}")
            case PointerButtonUp =>
                let idx = this.hitTest(e.fx, e.fy)
                println("[pointer] up at (${e.fx}, ${e.fy}) hit=${idx}")
                if (this.barDragging) {
                    this.barDragging = false
                    this.pressedIdx = -1
                    return
                }
                if (idx >= 0 && idx == this.pressedIdx) {
                    this.dispatchClick(idx)
                }
                this.pressedIdx = -1
            case PointerMove =>
                if (this.barDragging) {
                    this.applyBar(this.barKind, Int32(e.fy))
                    return
                }
                if (this.pressedIdx >= 0) {
                    this.updateSliderDrag(e.fx, e.fy)
                } else if (e.flags != 0) {
                    println("[drag] (${e.fx}, ${e.fy}) btn=${e.flags}")
                }
                case PointerWheel =>
                    let widx = this.hitTest(e.fx, e.fy)
                    var scrolled = false
                    let svIdx = this.scrollNodeAt(e.fx, e.fy)
                    if (svIdx >= 0) {
                        /* 通用滚动容器：滚轮一次 40 DIP，按内容高度夹取 */
                        let dir: Int32 = if (e.c > 0) { -1 } else { 1 }
                        let step: Int32 = if (e.c >= 3 || e.c <= -3) { 80 } else { 40 }
                        let before = this.scrollY
                        this.setScrollOffset(this.scrollY + dir * step)
                        if (getVariable("CW_DEBUG_WHEEL") == Some("1")) {
                            println("[wheel] sv=${svIdx} before=${before} after=${this.scrollY} max=${this.scrollMax()}")
                        }
                        if (before != this.scrollY) {
                            println("[scroll] offset=${this.scrollY} max=${this.scrollMax()}")
                        }
                        scrolled = true
                    }
                    if (widx >= 0) {
                        let nodes2 = ArrayList<LayoutNode>()
                        this.sizeLock.lock()
                        let (w2, s2) = try { (this.renderW, this.renderScale) } finally { this.sizeLock.unlock() }
                        layoutTreeWithScroll(this.view(), 24, 24, Float64(w2) / Float64(s2), nodes2, this.scrollProvider())
                        if (widx >= 0 && Int64(widx) < nodes2.size && nodes2[Int64(widx)].kind == 9) {
                            /* 表格滚轮：改首行，选中行不动 */
                            let n9 = Int32(this.tableData.size)
                            let maxS9: Int32 = if (n9 > this.tableVisible) { n9 - this.tableVisible } else { 0 }
                            var d9: Int32 = if (e.c > 0) { -1 } else { 1 }
                            if (e.c >= 3 || e.c <= -3) { d9 = d9 * 2 }
                            var v9 = nodes2[Int64(widx)].scroll + d9
                            if (v9 < 0) { v9 = 0 }
                            if (v9 > maxS9) { v9 = maxS9 }
                            this.tableScroll = v9
                            println("[table] scroll first=${v9} rows=${this.tableVisible} total=${n9}")
                            this.requestRedraw()
                            scrolled = true
                        } else if (widx >= 0 && Int64(widx) < nodes2.size && nodes2[Int64(widx)].kind == 6) {
                            /* 列表滚轮：只改首行下标，选中行不变 */
                            let n = Int32(this.listItems.size)
                            let maxS: Int32 = if (n > this.listRows) { n - this.listRows } else { 0 }
                            var delta: Int32 = if (e.c > 0) { -1 } else { 1 }
                            if (e.c >= 3 || e.c <= -3) { delta = delta * 2 }
                            var v = Int32(nodes2[Int64(widx)].scroll) + delta
                            if (v < 0) { v = 0 }
                            if (v > maxS) { v = maxS }
                            this.listScroll = v
                            println("[list] scroll first=${v} rows=${this.listRows} total=${n}")
                            this.requestRedraw()
                            scrolled = true
                        } else if (Int64(widx) < nodes2.size && nodes2[Int64(widx)].kind == 7) {
                            let lines7 = this.taLines(this.taWrapWidth())
                            let rows7: Int32 = if (this.taRows > 0) { this.taRows } else { Int32(1) }
                            let maxS7: Int32 = if (Int32(lines7.size) > rows7) { Int32(lines7.size) - rows7 } else { Int32(0) }
                            this.taScroll = this.taScroll + (if (e.c > 0) { -1 } else { 1 })
                            if (this.taScroll < 0) { this.taScroll = 0 }
                            if (this.taScroll > maxS7) { this.taScroll = maxS7 }
                            this.requestRedraw()
                            scrolled = true
                        } else if (Int64(widx) < nodes2.size && nodes2[Int64(widx)].kind == 3) {
                            let lines = this.inputLines(264.0)
                            let maxS: Int32 = if (lines.size > Int64(3)) { Int32(lines.size) - 3 } else { Int32(0) }
                            /* 滚轮向下（delta<0）看后面的行，向上看前面的行 */
                            this.scrollLine = this.scrollLine + (if (e.c > 0) { -1 } else { 1 })
                            if (this.scrollLine < 0) { this.scrollLine = 0 }
                            if (this.scrollLine > maxS) { this.scrollLine = maxS }
                            this.requestRedraw()
                            scrolled = true
                        }
                    }
                    if (!scrolled) { println("[wheel] delta=${e.c} at (${e.fx}, ${e.fy})") }
            case Key => this.reportKey(true, e)
            case KeyUp => this.reportKey(false, e)
            case Text =>
                println("[text] codepoint=${e.a}")
                if (this.focusIsTextArea()) {
                    if (e.a == 8) {
                        this.taSnapshot()
                        this.taDeleteBackward()
                    } else if (e.a >= 32) {
                        this.taSnapshot()
                        this.taInsertText(this.codepointToString(e.a))
                    }
                    this.preedit.clear()
                    println("[textarea] len=${this.taChars.size} caret=${this.taCaret}")
                    this.requestRedraw()
                } else if (this.focusIsInput()) {
                    if (!this.focusedInputReadOnly()) {
                        if (e.a == 8) {
                            this.snapshot()
                            this.deleteBackward()
                        } else if (e.a >= 32) {
                            this.snapshot()
                            this.insertText(this.codepointToString(e.a))
                        }
                    }
                    this.preedit.clear()
                    println("[input] len=${this.typed.size} caret=${this.caret} text=${this.typedText()}")
                    this.requestRedraw()
                }
            case ImePreedit =>
                /* 只有显式开启内联预编辑时才消费预编辑串；默认关闭（中文直接上屏） */
                if (this.preeditEnabled && this.focusIsInput()) {
                    if (e.a == -1) {
                        this.preedit.clear()
                    } else if (e.a >= 32) {
                        this.preedit.add(this.codepointToString(e.a))
                    }
                    this.requestRedraw()
                }
            case Redraw => this.requestRender()
            case _ => ()
        }
    }


    func hitTest(x: Float32, y: Float32): Int32 {
        var w: Int32 = 0
        var s: Float32 = 1.0
        this.sizeLock.lock()
        try {
            w = this.renderW
            s = this.renderScale
        } finally {
            this.sizeLock.unlock()
        }
        if (w <= 0) {
            return -1
        }
        let xd = x
        let yd = y
        var cached = false
        this.sizeLock.lock()
        cached = this.layoutW == w && this.layoutS == s && this.layoutCache.size > 0
        this.sizeLock.unlock()
        let nodes = ArrayList<LayoutNode>()
        if (cached) {
            for (n0 in this.layoutCache) { nodes.add(n0) }
        } else {
            layoutTreeWithScroll(this.view(), 24, 24, Float64(w) / Float64(s), nodes, this.scrollProvider())
            this.sizeLock.lock()
            this.layoutCache = nodes
            this.layoutW = w
            this.layoutS = s
            this.sizeLock.unlock()
        }
        var i: Int32 = 0
        for (n in nodes) {
            /* 被滚动容器裁掉的部分不可点 */
            if (n.clipY0 >= 0 && (n.y + n.height <= n.clipY0 || n.y >= n.clipY1)) {
                i++
                continue
            }
            if (this.isFocusableKind(n.kind) && Float64(xd) >= Float64(n.x) && Float64(xd) <= Float64(n.x + n.width) &&
                Float64(yd) >= Float64(n.y) && Float64(yd) <= Float64(n.y + n.height)) {
                return i
            }
            i++
        }
        return -1
    }

    /* 发布无障碍快照（名称/值/类型/矩形，DIP）。名称与值分开：值走 ValuePattern。
     * 动作模式（Invoke/Toggle）由 C 侧 UIA 桥按 kind 暴露，见 §5.3。 */

    func dispatchClick(idx: Int32): Unit {
        /* 禁用控件不响应点击（按钮/复选框/下拉框有 enabled 语义） */
        let hitNodes = this.layoutCache
        if (idx >= 0 && Int64(idx) < Int64(hitNodes.size)) {
            let hn = hitNodes[Int64(idx)]
            if (!hn.enabled && (hn.kind == 1 || hn.kind == 4 || hn.kind == 10)) {
                return
            }
        }
        var w: Int32 = 0
        var s: Float32 = 1.0
        this.sizeLock.lock()
        try {
            w = this.renderW
            s = this.renderScale
        } finally {
            this.sizeLock.unlock()
        }
        let nodes = ArrayList<LayoutNode>()
        layoutTreeWithScroll(this.view(), 24, 24, Float64(w) / Float64(s), nodes, this.scrollProvider())
        if (idx >= 0 && Int64(idx) < nodes.size) {
            let node = nodes[Int64(idx)]
            if (node.kind == 5) {
                let wt: Float64 = if (node.width <= 0) { 1.0 } else { Float64(node.width) }
                var v: Float64 = (Float64(this.pressedX) - Float64(node.x) - 6.0) / (wt - 12.0)
                if (v < 0.0) { v = 0.0 }
                if (v > 1.0) { v = 1.0 }
                this.onSlide(v)
                this.requestRedrawRect(Float32(node.x), Float32(node.y), Float32(node.width), Float32(node.height))
            } else if (node.kind == 11) {
                /* 范围滑块：点击轨道直接跳到对应值（按步长吸附） */
                let wt: Float64 = if (node.width <= 0) { 1.0 } else { Float64(node.width) }
                let ratio: Float64 = clamp01((Float64(this.pressedX) - Float64(node.x) - 6.0) / (wt - 12.0))
                this.applyRangeSlider(node, ratio)
                this.requestRedrawRect(Float32(node.x), Float32(node.y), Float32(node.width), Float32(node.height))
            } else if (node.kind == 6) {
                /* 列表：点中哪一行就选中哪一行 */
                let rows: Int32 = if (node.rows > Int32(0)) { node.rows } else { Int32(1) }
                let first = this.listFirstRow(node)
                var row = Int32((Float64(this.pressedY) - Float64(node.y)) / 28.0)
                if (row < 0) { row = 0 }
                if (row >= rows) { row = rows - 1 }
                this.listScroll = first
                this.setListSel(first + row)
            } else if (node.kind == 9) {
                /* 表格：点中哪一行就选中哪一行（表头占一行高） */
                let rows9: Int32 = if (node.rows > 0) { node.rows } else { Int32(1) }
                let first9 = this.tableFirstRow(node)
                var row9 = Int32((Float64(this.pressedY) - Float64(node.y) - 26.0) / 26.0)
                if (row9 < 0) { row9 = 0 }
                if (row9 >= rows9) { row9 = rows9 - 1 }
                this.tableScroll = first9
                this.setTableSel(first9 + row9)
                match (this.tableOnSelect) {
                    case Some(f) => f(this.tableSel)
                    case None => ()
                }
            } else if (node.kind == 10) {
                this.selectOpen = !this.selectOpen
                this.selectOptions = node.options
                this.selectSel = node.sel
                this.selectOnSelect = node.onSelect
                println("[select] expanded=${this.selectOpen} idx=${this.selectSel} options=${this.selectOptions.size}")
                this.requestRedrawRect(Float32(node.x), Float32(node.y), Float32(node.width), Float32(node.height + 24 * Int32(node.options.size)))
            } else if (node.kind == 4) {
                this.onCheckChange(!this.checked)
                this.requestRedrawRect(Float32(node.x), Float32(node.y), Float32(node.width), Float32(node.height))
            } else {
                match (node.onClick) {
                    case Some(f) => f()
                    case None => ()
                }
            }
        }
    }

    /* 不依赖渲染即可发布无障碍快照：布局是纯计算，会话 0 之类没有窗口合成时也能用 */
}
