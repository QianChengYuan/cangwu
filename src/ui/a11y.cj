package cangwu.ui

import cangwu.core.*
import cangwu.ffi.*
import std.collection.*

extend App {
    func publishA11yFrom(nodes: ArrayList<LayoutNode>): Unit {
        let out = ArrayList<CwA11yNode>()
        let valueText = this.typedText()
        let checkedNow = this.checked
        let ratioNow = this.ratio
        let taText = this.textAreaText()
        /* 焦点节点下标：按 focusableIndex 的同一套可聚焦顺序反查，用于 node.state 的第 1 位（2） */
        var focusNodeIdx: Int32 = -1
        if (this.focusIdx >= 0) {
            var ni: Int32 = 0
            var ki: Int32 = 0
            for (nn in nodes) {
                if (this.isFocusableKind(nn.kind)) {
                    if (ki == this.focusIdx) {
                        focusNodeIdx = ni
                    }
                    ki++
                }
                ni++
            }
        }
        var i: Int32 = 0
        for (n in nodes) {
            let focusBit: Int32 = if (i == focusNodeIdx) { 2 } else { 0 }
            match (n.kind) {
                case 0 => out.add(CwA11yNode(0, n.x, n.y, n.width, n.height, n.label, "", focusBit))
                case 1 => out.add(CwA11yNode(1, n.x, n.y, n.width, n.height, n.label, "", focusBit))
                case 3 =>
                    out.add(CwA11yNode(3, n.x, n.y, n.width, n.height, "输入框", valueText, focusBit))
                case 4 =>
                    let st4: Int32 = focusBit + (if (checkedNow) { 1 } else { 0 })
                    out.add(CwA11yNode(4, n.x, n.y, n.width, n.height, n.label, "", st4))
                case 5 =>
                    let pct = Int32(ratioNow * 100.0 + 0.5)
                    out.add(CwA11yNode(5, n.x, n.y, n.width, n.height, n.label, "${pct}%", focusBit))
                case 11 =>
                    let span11 = n.maxValue - n.minValue
                    let pct11: Int32 = if (span11 <= 0.0) { 0 } else { Int32(clamp01((n.value - n.minValue) / span11) * 100.0 + 0.5) }
                    out.add(CwA11yNode(11, n.x, n.y, n.width, n.height, n.label, "${pct11}%", focusBit))
                case 6 =>
                    /* 列表对无障碍只暴露「N 项、当前选中第 M 项」，行内容由虚拟化滚动决定，不逐行展开 */
                    let selTxt = if (n.sel >= 0) { "，选中第 ${n.sel + 1} 项" } else { "" }
                    out.add(CwA11yNode(6, n.x, n.y, n.width, n.height, "列表", "${n.items.size} 项${selTxt}", focusBit))
                case 7 =>
                    out.add(CwA11yNode(7, n.x, n.y, n.width, n.height, "多行编辑区", taText, focusBit))
                case 9 =>
                    let selTxt9 = if (n.sel >= 0) { "，选中第 ${n.sel + 1} 行" } else { "" }
                    out.add(CwA11yNode(9, n.x, n.y, n.width, n.height, "表格", "${n.tableRows.size} 行${selTxt9}", focusBit))
                case 10 =>
                    let cur10 = if (n.sel >= 0 && Int64(n.sel) < Int64(n.options.size)) { n.options[Int64(n.sel)] } else { "" }
                    out.add(CwA11yNode(10, n.x, n.y, n.width, n.height, "下拉框", cur10, focusBit))
                case 8 =>
                    let (content, viewport) = this.scrollMetrics()
                    let maxOff: Int32 = if (content > viewport) { content - viewport } else { Int32(0) }
                    out.add(CwA11yNode(8, n.x, n.y, n.width, n.height, "滚动区域",
                        "偏移 ${this.scrollY} / 上限 ${maxOff}", focusBit))
                case _ => ()
            }
            i++
        }
        this.lastA11y = out
        publishA11y(out)
    }

    /* 无障碍快照的文本形式（双平台可断言：Linux 侧虽无 AT-SPI 桥，快照本身一样可测） */

    public func accessibilitySnapshot(): String {
        var text = ""
        for (n in this.lastA11y) {
            text = text + "[a11y] kind=${n.kind} name=${n.name} value=${n.value} state=${n.state}\n"
        }
        return text
    }


    public func publishA11yNow(): String {
        let nodes = ArrayList<LayoutNode>()
        let w = if (this.renderW > 0) { Float64(this.renderW) } else { 800.0 }
        let s = if (this.renderScale > 0.0) { Float64(this.renderScale) } else { 1.0 }
        layoutTreeWithScroll(this.view(), 24, 24, w / Float64(s), nodes, this.scrollProvider())
        this.publishA11yFrom(nodes)
        return this.accessibilitySnapshot()
    }

    /* 把 App 持有的滚动状态注入布局：拖动滚动条只改状态，元素树的 scroll 参数可能仍是旧值 */
}
