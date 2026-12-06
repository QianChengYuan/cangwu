package cangwu.ui

import cangwu.core.*
import cangwu.ffi.*
import std.collection.*
import std.collection.concurrent.*
import std.env.getVariable
import std.sync.*
import std.time.DateTime

/*
 * cangwu.ui —— 组件层（Phase 1：Element 树 + 手写 builder + 布局 + 命中测试）
 *
 * 线程模型（§3.1 的第一步）：
 *   - C UI 线程只做事件回调与状态更新，不执行光栅；
 *   - 渲染请求经 LinkedBlockingQueue 交给 spawn 出来的语言线程；
 *   - 渲染线程取帧槽 → 画 → submit，C UI 线程只负责 present。
 */
class InputLine {
    let start: Int32
    let text: String
    let width: Float64

    init(start: Int32, text: String, width: Float64) {
        this.start = start
        this.text = text
        this.width = width
    }
}

/* 输入框的编辑快照：按字符分解的文本 + 光标/锚点，用于撤销/重做。
 * 直接存 ArrayList<String> 的副本，恢复时整体替换，避免逐字 diff。 */
class EditState {
    let chars: ArrayList<String>
    let caret: Int32
    let anchor: Int32

    init(chars: ArrayList<String>, caret: Int32, anchor: Int32) {
        this.chars = chars
        this.caret = caret
        this.anchor = anchor
    }
}

class RenderJob {
    let w: Int32
    let h: Int32
    let s: Float32
    let exit: Bool

    init(w: Int32, h: Int32, s: Float32, exit: Bool) {
        this.w = w
        this.h = h
        this.s = s
        this.exit = exit
    }
}

public class App {
    private let token: UInt64
    private let closed = AtomicBool(false)
    private let runLock = Mutex()
    private var ran: Bool = false
    private var exitCode: Int32 = 0
    private var counter: Int64 = 0
    private var checked: Bool = false
    private var ratio: Float64 = 0.35
    private var layoutCache = ArrayList<LayoutNode>()
    private var layoutW: Int32 = -1
    private var layoutS: Float32 = -1.0
    private let dirty = AtomicBool(true)
    private var fullDirty: Bool = true
    private var dX: Int32 = -1
    private var dY: Int32 = 0
    private var dW: Int32 = 0
    private var dH: Int32 = 0
    private var typed: ArrayList<String> = ArrayList<String>()
    private var preedit: ArrayList<String> = ArrayList<String>()
    /** 输入法内联预编辑开关（默认关闭，见 setImePreedit） */
    private var preeditEnabled: Bool = false
    private var caret: Int32 = 0
    private var scrollLine: Int32 = 0
    /** 模态视图是否打开（MVP 用全窗口模态页模拟对话框） */
    private var modalOpen: Bool = false
    /** 自定义视图（setView 注入）；为 None 时渲染内置演示页 */
    private var customView: Option<() -> Element> = None
    private var anchor: Int32 = 0
    /* 编辑历史（Ctrl+Z / Ctrl+Y）；快照在每次改动前压入，最多保留 100 步 */
    private var undoStack: ArrayList<EditState> = ArrayList<EditState>()
    private var redoStack: ArrayList<EditState> = ArrayList<EditState>()
    /* 光标闪烁：只在输入框获得焦点时切换，靠局部重绘而不是整帧 */
    private var caretOn: Bool = true
    /* 双击选词：记录上次按下时间与位置（毫秒 + DIP 坐标） */
    private var lastClickMs: Int64 = 0
    private var lastClickX: Float32 = 0.0
    private var lastClickY: Float32 = 0.0
    /* 多行编辑区（TextArea）：独立于输入框的缓冲、光标、选择、撤销栈与滚动行 */
    private var taChars: ArrayList<String> = ArrayList<String>()
    private var taCaret: Int32 = 0
    private var taAnchor: Int32 = 0
    private var taScroll: Int32 = 0
    private var taRows: Int32 = 10
    /* 通用滚动容器的偏移（DIP）：MVP 一个窗口一个滚动容器，与输入框/多行区一致 */
    private var scrollY: Int32 = 0
    /* 最近一次发布的无障碍节点（供 accessibilitySnapshot() 断言） */
    private var lastA11y: ArrayList<CwA11yNode> = ArrayList<CwA11yNode>()
    private var taUndo: ArrayList<EditState> = ArrayList<EditState>()
    private var taRedo: ArrayList<EditState> = ArrayList<EditState>()

    /* 渲染线程与尺寸快照（C UI 线程写、渲染线程读，统一在 sizeLock 下） */
    private let renderQ = LinkedBlockingQueue<RenderJob>(4)
    private let sizeLock = Mutex()
    private var renderW: Int32 = 0
    private var renderH: Int32 = 0
    private var renderScale: Float32 = 1.0
    private let rendererDone = AtomicBool(false)
    private var renderer: Option<Future<Unit>> = None
    private var blinker: Option<Future<Unit>> = None

    private var pressedX: Float32 = -1.0
    private var pressedY: Float32 = -1.0
    private var pressedIdx: Int32 = -1
    /* 滚动条拖动（v1.58）：kind 6/7/8/9 的右侧竖条可按住拖动，点轨道按比例跳转 */
    private var barDragging: Bool = false
    private var barKind: Int32 = 0
    private var barGrab: Int32 = 0
    private var focusIdx: Int32 = -1   /* 键盘焦点：Tab 在按钮间循环，Enter 触发 */

    /* 虚拟化列表（演示用数据）；只有 [listScroll, listScroll+listRows) 参与绘制 */
    private var listItems: ArrayList<String> = ArrayList<String>()
    private var listSel: Int32 = 0
    private var listScroll: Int32 = 0
    private var listRows: Int32 = 6
    /* 表格（kind 9）与下拉框（kind 10）状态 */
    private var tableHeaders: Array<String> = Array<String>()
    private var tableData: Array<Array<String>> = Array<Array<String>>()
    private var tableSel: Int32 = 0
    private var tableScroll: Int32 = 0
    private var tableVisible: Int32 = 6
    private var selectOptions: Array<String> = Array<String>()
    private var selectSel: Int32 = 0
    private var selectOpen: Bool = false
    private var selectOnSelect: Option<(Int32) -> Unit> = None
    private var tableOnSelect: Option<(Int32) -> Unit> = None
    private var selPopupX: Float32 = 0.0
    private var selPopupY: Float32 = 0.0
    private var selPopupW: Float32 = 0.0

    public init(spec: WindowSpec) {
        this.token = createApp(spec.title,
            Int32(spec.width + 0.5), Int32(spec.height + 0.5),
            resizable: spec.resizable)
        registerHandler(this.token, { e => this.onNativeEvent(e) })
        /* 平台层默认用 CW_IME_PREEDIT=1 决定是否内联预编辑，这里同步一次，
         * 免得「平台开了、界面层却把预编辑事件丢掉」 */
        let envPre = getVariable("CW_IME_PREEDIT")
        this.preeditEnabled = match (envPre) {
            case Some(v) => v == "1"
            case None => false
        }
        this.renderer = Some(spawn { this.renderLoop() })
        this.blinker = Some(spawn { this.blinkLoop() })
        // C 建窗时已投递过 resize，但那时 handler 尚未注册；主动投递一次 Redraw 补首帧
        postRedraw(this.token)
    }

    private func typedText(): String {
        var s = ""
        for (t in this.typed) {
            s = s + t
        }
        return s
    }

    private func preeditText(): String {
        var s = ""
        for (t in this.preedit) {
            s = s + t
        }
        return s
    }

    private func codepointToString(cp: Int32): String {
        if (cp < 0 || cp > 0x10FFFF) {
            return "?"
        }
        return String(Rune(cp))
    }

    /* 视图函数：由状态派生元素树（§3.3 单向数据流） */
    private func view(): Element {
        /* 自定义视图优先：库使用者用 setView 接管整棵树，MVP 内置演示页不再渲染 */
        match (this.customView) {
            case Some(f) => return f()
            case None => ()
        }
        if (this.modalOpen) {
            return column([
                text("示例对话框"),
                spacer(8.0),
                text("这是 MVP 的模态视图（全窗口）。按 Esc 或点下方按钮关闭。"),
                spacer(16.0),
                button("确定", { => this.closeModal() })
            ])
        }
        return column([
            text("苍梧 Hello Counter"),
            spacer(12.0),
            text("已点击 ${this.counter} 次"),
            spacer(12.0),
            textInput(this.typedText()),
            spacer(12.0),
            button("点我 +1", { => this.onCountClick() }),
            spacer(12.0),
            button("打开对话框", { => this.openModal() }),
            spacer(12.0),
            checkbox("启用示例开关", this.checked, { v => this.onCheckChange(v) }),
            spacer(12.0),
            slider("音量", this.ratio, { v => this.onSlide(v) })
        ])
    }

    /* 滚动条几何（DIP 绝对坐标）：(maxOffset, trackTop, trackH, thumbH, thumbTop)，
     * maxOffset<=0 表示当前不可滚动（不画拖动热区）。 */
    private func barGeometry(n: LayoutNode): (Int32, Int32, Int32, Int32, Int32) {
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
    private func barAt(n: LayoutNode, x: Float32, y: Float32): Bool {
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
    private func applyBar(kind: Int32, y: Int32): Unit {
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

    private func updateSliderDrag(x: Float32, y: Float32): Unit {
        let nodes = ArrayList<LayoutNode>()
        this.sizeLock.lock()
        let (w, s) = try { (this.renderW, this.renderScale) } finally { this.sizeLock.unlock() }
        if (w <= 0) { return }
        layoutTreeWithScroll(this.view(), 24, 24, Float64(w) / Float64(s), nodes, this.scrollProvider())
        if (Int64(this.pressedIdx) >= nodes.size) { return }
        let node = nodes[Int64(this.pressedIdx)]
        if (node.kind != 5) { return }
        let wt: Float64 = if (node.width <= 0) { 1.0 } else { Float64(node.width) }
        var v: Float64 = (Float64(x) - Float64(node.x) - 6.0) / (wt - 12.0)
        if (v < 0.0) { v = 0.0 }
        if (v > 1.0) { v = 1.0 }
        this.onSlide(v)
        this.requestRedrawRect(Float32(node.x), Float32(node.y), Float32(node.width), Float32(node.height))
    }

    private func onSlide(v: Float64): Unit {
        this.ratio = v
        println("[slider] value=${v}")
    }

    private func onCheckChange(v: Bool): Unit {
        this.checked = v
        println("[checkbox] checked=${v}")
    }

    /** 打开模态视图。 */
    public func openModal(): Unit {
        this.modalOpen = true
        this.requestRedraw()
    }

    /** 关闭模态视图。 */
    public func closeModal(): Unit {
        this.modalOpen = false
        this.requestRedraw()
    }

    private func onCountClick(): Unit {
        this.counter++
        println("[counter] now ${this.counter}")
        this.requestRedrawRect(24.0, 80.0, 700.0, 40.0)
    }

    private func onNativeEvent(e: CwEvent): Unit {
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
                    if (Int64(this.pressedIdx) < nodes.size && (nodes[Int64(this.pressedIdx)].kind == 3 || nodes[Int64(this.pressedIdx)].kind == 4 || nodes[Int64(this.pressedIdx)].kind == 5 || nodes[Int64(this.pressedIdx)].kind == 6 || nodes[Int64(this.pressedIdx)].kind == 7 || nodes[Int64(this.pressedIdx)].kind == 9 || nodes[Int64(this.pressedIdx)].kind == 10)) {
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
                        this.taInsertText(codepointToString(e.a))
                    }
                    this.preedit.clear()
                    println("[textarea] len=${this.taChars.size} caret=${this.taCaret}")
                    this.requestRedraw()
                } else if (this.focusIsInput()) {
                    if (e.a == 8) {
                        this.snapshot()
                        this.deleteBackward()
                    } else if (e.a >= 32) {
                        this.snapshot()
                        this.insertText(codepointToString(e.a))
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
                        this.preedit.add(codepointToString(e.a))
                    }
                    this.requestRedraw()
                }
            case Redraw => this.requestRender()
            case _ => ()
        }
    }

    private func reportKey(down: Bool, e: CwEvent): Unit {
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
    private func handleShortcut(vk: Int32, flags: UInt32): Unit {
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
            /* 剪贴板与撤销重做：X11 与 Win32 的 VK 值一致（C/X/V/Z/Y/A） */
            if (ctrl && vk == 67) { this.copySelection(); return }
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

    private func typedPrefix(n: Int32): String {
        var s = ""
        var i: Int32 = 0
        for (ch in this.typed) {
            if (i >= n) { break }
            s = s + ch
            i++
        }
        return s
    }

    private func deleteBackward(): Unit {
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

    private func removeSelection(): Unit {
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

    private func replaceSelectionWith(s: String): Unit {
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

    private func moveCaretLine(dir: Int32, wider: Bool): Unit {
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

    private func moveCaret(delta: Int32, wider: Bool): Unit {
        var c = this.caret + delta
        if (c < 0) { c = 0 }
        if (Int64(c) > this.typed.size) { c = Int32(this.typed.size) }
        this.caret = c
        if (!wider) { this.anchor = c }
        this.requestRedraw()
    }


    private func joinChars(chars: ArrayList<String>): String {
        var s = ""
        for (c in chars) { s = s + c }
        return s
    }

    private func substring(from: Int32, to: Int32): String {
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
    private func inputLines(wrapW: Float64): ArrayList<InputLine> {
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

    private func caretLine(lines: ArrayList<InputLine>): Int32 {
        var idx: Int32 = 0
        var i: Int32 = 0
        for (ln in lines) {
            if (this.caret >= ln.start) { idx = i }
            i++
        }
        return idx
    }

    private func ensureCaretVisible(): Unit {
        let lines = this.inputLines(264.0)
        let cl = this.caretLine(lines)
        if (cl < this.scrollLine) { this.scrollLine = cl }
        if (cl > this.scrollLine + 2) { this.scrollLine = cl - 2 }
        if (this.scrollLine < 0) { this.scrollLine = 0 }
    }

    /* 把文本按显示宽度截断（用于预编辑串不越出输入框右边界）。 */
    private func fitText(s: String, px: Float64, maxW: Float64): String {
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

    private func nowMs(): Int64 {
        return DateTime.now().toUnixTimeStamp().toMilliseconds()
    }

    /* 改动前压快照；重做栈随之失效。最多保留 100 步，防止长文本编辑吃内存。 */
    private func snapshot(): Unit {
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

    private func applyState(s: EditState): Unit {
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

    private func undo(): Unit {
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

    private func redo(): Unit {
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

    private func selectedText(): String {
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

    private func copySelection(): Unit {
        let s = this.selectedText()
        if (s.isEmpty()) {
            println("[clipboard] copy skipped (no selection)")
            return
        }
        let st = setClipboardText(s)
        println("[clipboard] copy len=${s.size} st=${st}")
    }

    private func cutSelection(): Unit {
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

    private func paste(): Unit {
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

    private func isWordChar(ch: String): Bool {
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
    private func selectWordAt(nodeX: Int32, nodeY: Int32, x: Float32, y: Float32): Unit {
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
    private func blinkLoop(): Unit {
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
    private func inputRectDip(): (Float32, Float32, Float32, Float32) {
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

    private func insertText(text: String): Unit {
        /* 逐字符插入（每个元素一个字符），这样 caret/anchor 是「字符下标」，
         * 粘贴多字文本时不会把整串塞进一个元素导致后续删除/选择错位。 */
        this.removeSelection()
        let n = ArrayList<String>()
        var cnt: Int32 = 0
        var inserted = false
        var i: Int32 = 0
        for (ch in this.typed) {
            if (!inserted && i == this.caret) {
                for (r in text.runes()) {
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
    private func setCaretAt(nodeX: Int32, nodeY: Int32, x: Float32, y: Float32): Unit {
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
    private func listFirstRow(n: LayoutNode): Int32 {
        if (n.scroll < 0) { return 0 }
        let last = Int32(n.items.size) - n.rows
        if (last < 0) { return 0 }
        return if (n.scroll > last) { last } else { n.scroll }
    }

    /* 让选中行保持在可见区间内 */
    private func ensureListVisible(): Unit {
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

    private func setListSel(idx: Int32): Unit {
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

    private func moveListSel(d: Int32): Unit {
        this.setListSel(this.listSel + d)
    }

    private func onListItem(idx: Int32): Unit {
        this.setListSel(idx)
    }

    /* 列表键盘焦点：focusIdx 指向的节点是 kind==6 */
    private func focusIsList(): Bool {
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

    private func tableFirstRow(n: LayoutNode): Int32 {
        if (n.scroll < 0) { return 0 }
        let last = Int32(n.tableRows.size) - n.rows
        if (last < 0) { return 0 }
        return if (n.scroll > last) { last } else { n.scroll }
    }

    private func ensureTableVisible(): Unit {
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

    private func setTableSel(idx: Int32): Unit {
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

    private func moveTableSel(d: Int32): Unit {
        this.setTableSel(this.tableSel + d)
    }

    private func focusIsTable(): Bool {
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

    private func isFocusableKind(k: Int32): Bool {
        return k == 1 || k == 3 || k == 4 || k == 5 || k == 6 || k == 7 || k == 9 || k == 10
    }

    private func focusIsSelect(): Bool {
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

    private func selectOptionAt(x: Float32, y: Float32): Int32 {
        if (!this.selectOpen) { return -1 }
        if (x < this.selPopupX || x > this.selPopupX + this.selPopupW) { return -1 }
        let row = Int32((Float64(y) - Float64(this.selPopupY)) / 24.0)
        if (row < 0) { return -1 }
        if (Int64(row) >= Int64(this.selectOptions.size)) { return -1 }
        return row
    }

    private func notifySelect(idx: Int32): Unit {
        match (this.selectOnSelect) {
            case Some(f) => f(idx)
            case None => ()
        }
    }

    private func setSelectIdx(idx: Int32): Unit {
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

    private func moveSelect(d: Int32): Unit {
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
    private func drawSelectPopup(fb: FrameBuffer, s: Float32): Unit {
        if (!this.selectOpen) { return }
        if (this.selectOptions.size == 0) { return }
        let x = Int32(Float64(this.selPopupX) * Float64(s) + 0.5)
        let y = Int32(Float64(this.selPopupY) * Float64(s) + 0.5)
        let w = Int32(Float64(this.selPopupW) * Float64(s) + 0.5)
        let rowH = Int32(24.0 * Float64(s) + 0.5)
        let h = rowH * Int32(this.selectOptions.size)
        fb.fillRect(x, y, w, h, UInt32(0xFF10151F))
        fb.fillRect(x, y, w, Int32(1.0 * Float64(s)), UInt32(0xFF3A4556))
        var i: Int32 = 0
        for (o in this.selectOptions) {
            let ry = y + i * rowH
            if (i == this.selectSel) {
                fb.fillRect(x + 1, ry, w - 2, rowH, UInt32(0xFF2B5A8C))
            }
            let ty = ry + (rowH - Int32(textHeight(16.0) * Float64(s) + 0.5)) / 2
            let fit = this.fitText(o, 16.0, Float64(this.selPopupW) - 20.0)
            fb.text(x + Int32(10.0 * Float64(s)), ty, Int32(16.0 * Float64(s) + 0.5), fit, UInt32(0xFFDCE6F2))
            i++
        }
    }

    /* 当前列表的可视区间（供 --list-test 与冒烟断言使用） */
    public func listVisibleRange(): (Int32, Int32, Int32) {
        let first = this.listScroll
        let total = Int32(this.listItems.size)
        var last = first + this.listRows
        if (last > total) { last = total }
        return (first, last, total)
    }

    private func focusableIndex(nodes: ArrayList<LayoutNode>, nodeIdx: Int32): Int32 {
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

    private func focusIsInput(): Bool {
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

    private func buttonCount(): Int32 {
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

    private func focusNext(): Unit {
        let total = this.buttonCount()
        if (total <= 0) { return }
        this.focusIdx = (this.focusIdx + 1) % total
        println("[focus] control #${this.focusIdx}")
        this.requestRedraw()
    }

    private func activateFocus(): Unit {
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

    private func onResize(e: CwEvent): Unit {
        if (e.a < 1 || e.b < 1) {
            /* 极小的中间态（拖动窗口边缘时会出现）：忽略，避免布局算出 0 宽
             * 后 acquireFrame 白等 40 次重试。 */
            println("[resize] ignored degenerate ${e.a} x ${e.b}")
            return
        }
        this.sizeLock.lock()
        try {
            this.renderW = e.a
            this.renderH = e.b
            this.renderScale = displayScale(this.token)
            gMeasureScale = this.renderScale
            this.layoutW = -1
            /* 尺寸变化必须整帧重画：否则 renderOneFrame 会因为 dirty=false 直接返回，
             * 窗口变大后在 Linux/X11 上留下未绘制的条带（Win32 同样存在该隐患）。 */
            this.fullDirty = true
        } finally {
            this.sizeLock.unlock()
        }
        this.dirty.store(true)
        println("[resize] ${e.a} x ${e.b} (logical ${e.fx} x ${e.fy})")
        this.requestRender()
    }

    /* 渲染线程主循环：只处理「画一帧」请求与退出哨兵 */
    private func renderLoop(): Unit {
        while (true) {
            match (this.renderQ.remove(Duration.minute)) {
                case Some(job) =>
                    if (job.exit) {
                        break
                    }
                    this.renderOneFrame(job.w, job.h, job.s)
                case None => continue
            }
        }
        this.rendererDone.store(true)
    }

    /* 渲染线程：取槽（忙则短暂重试）→ 画 → submit；失败不让 UI 线程阻塞 */
    private func renderOneFrame(w: Int32, h: Int32, s: Float32): Unit {
        if (w <= 0 || h <= 0) {
            return
        }
        if (!this.dirty.compareAndSwap(true, false)) { return }
        var full = false
        var rx: Int32 = 0
        var ry: Int32 = 0
        var rw: Int32 = 0
        var rh: Int32 = 0
        this.sizeLock.lock()
        try {
            full = this.fullDirty
            rx = this.dX; ry = this.dY; rw = this.dW; rh = this.dH
            this.fullDirty = false
            this.dW = 0; this.dH = 0; this.dX = -1
        } finally {
            this.sizeLock.unlock()
        }
        if (!full && (rw <= 0 || rh <= 0)) {
            return
        }
        var tries = 0
        while (tries < 40) {
            match (acquireFrame(this.token)) {
                case Some(fb) =>
                    try {
                        this.renderFrame(fb, w, h, s)
                        if (full) {
                            fb.submit()
                        } else {
                            fb.submitRect(rx, ry, rw, rh)
                        }
                    } catch (err: Exception) {
                        fb.release()
                        println("[cangwu] paint failed: ${err.message}")
                        this.restoreDirtyFull()
                    }
                    return
                case None =>
                    tries++
                    sleep(Duration.millisecond * 3)
            }
        }
        /* 40 次仍拿不到槽：本帧被丢弃，但 dirty 已在开头消费掉。
         * 不补回来就永远少一次重画，窗口会停在旧画面上（错位色带）。 */
        println("[cangwu] acquire frame timeout, retry on next redraw")
        this.restoreDirtyFull()
    }

    /* 让下一次渲染是整帧重画：把已消费的 dirty/fullDirty 恢复回来。 */
    private func restoreDirtyFull(): Unit {
        this.sizeLock.lock()
        try {
            this.fullDirty = true
        } finally {
            this.sizeLock.unlock()
        }
        this.dirty.store(true)
        this.requestRender()
    }

    private func enqueueRender(): Unit {
        var w: Int32 = 0
        var h: Int32 = 0
        var s: Float32 = 1.0
        this.sizeLock.lock()
        try {
            w = this.renderW
            h = this.renderH
            s = this.renderScale
        } finally {
            this.sizeLock.unlock()
        }
        if (!this.renderQ.tryAdd(RenderJob(w, h, s, false))) {
            /* 队列满：丢弃本帧，下一次 Redraw 会再来 */
        }
    }

    /* 命中测试：按钮节点（kind==1）包含 DIP 点则返回节点下标，否则 -1 */
    /* ---- 多行编辑区（TextArea）：折行、光标、选择、撤销、滚动 ---- */

    private func taText(): String {
        return this.joinChars(this.taChars)
    }

    /* 折行宽度：节点内宽减去左右内边距与滚动条宽度 */
    private func taWrapWidth(): Float64 {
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

    private func taLines(wrapW: Float64): ArrayList<InputLine> {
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

    private func taLineOf(lines: ArrayList<InputLine>): Int32 {
        var idx: Int32 = 0
        var i: Int32 = 0
        for (ln in lines) {
            if (this.taCaret >= ln.start) { idx = i }
            i++
        }
        return idx
    }

    private func taEnsureVisible(): Unit {
        let lines = this.taLines(this.taWrapWidth())
        let cl = this.taLineOf(lines)
        let rows: Int32 = if (this.taRows > 0) { this.taRows } else { Int32(1) }
        if (cl < this.taScroll) { this.taScroll = cl }
        if (cl > this.taScroll + rows - 1) { this.taScroll = cl - rows + 1 }
        if (this.taScroll < 0) { this.taScroll = 0 }
    }

    private func taSnapshot(): Unit {
        let copy = ArrayList<String>()
        for (ch in this.taChars) { copy.add(ch) }
        this.taUndo.add(EditState(copy, this.taCaret, this.taAnchor))
        if (this.taUndo.size > 100) { this.taUndo.remove(at: 0) }
        this.taRedo.clear()
    }

    private func taApplyState(st: EditState): Unit {
        let copy = ArrayList<String>()
        for (ch in st.chars) { copy.add(ch) }
        this.taChars = copy
        this.taCaret = st.caret
        this.taAnchor = st.anchor
        this.taEnsureVisible()
        this.requestRedraw()
    }

    private func taUndoStep(): Unit {
        if (this.taUndo.isEmpty()) { println("[undo] empty"); return }
        let copy = ArrayList<String>()
        for (ch in this.taChars) { copy.add(ch) }
        this.taRedo.add(EditState(copy, this.taCaret, this.taAnchor))
        let st = this.taUndo.remove(at: this.taUndo.size - 1)
        this.taApplyState(st)
        println("[undo] len=${this.taChars.size} caret=${this.taCaret}")
    }

    private func taRedoStep(): Unit {
        if (this.taRedo.isEmpty()) { println("[redo] empty"); return }
        let copy = ArrayList<String>()
        for (ch in this.taChars) { copy.add(ch) }
        this.taUndo.add(EditState(copy, this.taCaret, this.taAnchor))
        let st = this.taRedo.remove(at: this.taRedo.size - 1)
        this.taApplyState(st)
        println("[redo] len=${this.taChars.size} caret=${this.taCaret}")
    }

    private func taSelRange(): (Int32, Int32) {
        let a = if (this.taAnchor < this.taCaret) { this.taAnchor } else { this.taCaret }
        let b = if (this.taAnchor < this.taCaret) { this.taCaret } else { this.taAnchor }
        return (a, b)
    }

    private func taDeleteRange(a: Int32, b: Int32): Unit {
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

    private func taInsertText(text: String): Unit {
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

    private func taDeleteBackward(): Unit {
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

    private func taSubstring(from: Int32, to: Int32): String {
        var s = ""
        var i: Int32 = 0
        for (ch in this.taChars) {
            if (i >= from && i < to) { s = s + ch }
            i++
        }
        return s
    }

    private func taSelectedText(): String {
        let (a, b) = this.taSelRange()
        return this.taSubstring(a, b)
    }

    private func taCopy(): Unit {
        let s = this.taSelectedText()
        if (s.size == 0) {
            println("[clipboard] copy empty")
            return
        }
        println("[clipboard] copy len=${s.size} st=${setClipboardText(s)}")
    }

    private func taCut(): Unit {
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

    private func taPaste(): Unit {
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

    private func taMoveLine(dir: Int32, wider: Bool): Unit {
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

    private func taMoveChar(delta: Int32, wider: Bool): Unit {
        this.taCaret = this.taCaret + delta
        if (this.taCaret < 0) { this.taCaret = 0 }
        if (this.taCaret > Int32(this.taChars.size)) { this.taCaret = Int32(this.taChars.size) }
        if (!wider) { this.taAnchor = this.taCaret }
        this.taEnsureVisible()
        this.requestRedraw()
    }

    private func taLineEdge(toEnd: Bool, wider: Bool): Unit {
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
    private func taCaretAt(nodeX: Int32, nodeY: Int32, x: Float32, y: Float32): Int32 {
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

    private func taSetCaretAt(nodeX: Int32, nodeY: Int32, x: Float32, y: Float32): Unit {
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
    private func scrollNodeAt(x: Float32, y: Float32): Int32 {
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
    private func scrollMetrics(): (Int32, Int32) {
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
    private func focusIsTextArea(): Bool {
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

    private func hitTest(x: Float32, y: Float32): Int32 {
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
    private func publishA11yFrom(nodes: ArrayList<LayoutNode>): Unit {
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

    private func dispatchClick(idx: Int32): Unit {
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
    public func publishA11yNow(): String {
        let nodes = ArrayList<LayoutNode>()
        let w = if (this.renderW > 0) { Float64(this.renderW) } else { 800.0 }
        let s = if (this.renderScale > 0.0) { Float64(this.renderScale) } else { 1.0 }
        layoutTreeWithScroll(this.view(), 24, 24, w / Float64(s), nodes, this.scrollProvider())
        this.publishA11yFrom(nodes)
        return this.accessibilitySnapshot()
    }

    /* 把 App 持有的滚动状态注入布局：拖动滚动条只改状态，元素树的 scroll 参数可能仍是旧值 */
    private func scrollProvider(): (Int32, Int32) -> Int32 {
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
    private func renderFrame(fb: FrameBuffer, w: Int32, h: Int32, s: Float32): Unit {
        if (w <= 0 || h <= 0) {
            return
        }
        var y: Int32 = 0
        while (y < h) {
            let r: Int32 = 26 + (y * 70) / h
            let g: Int32 = 38 + (y * 40) / h
            let b: Int32 = 64
            let rgb: Int32 = (r << 16) | (g << 8) | b
            let color: UInt32 = UInt32(0xFF000000) | UInt32(rgb)
            fb.fillRect(0, y, w, 1, color)
            y++
        }
        fb.fillRect(0, 0, w, 8, UInt32(0xFF4E9A8B))
        fb.fillRect(0, h - 8, w, 8, UInt32(0xFF2B4C6F))

        let nodes = ArrayList<LayoutNode>()
        layoutTreeWithScroll(this.view(), 24, 24, Float64(w) / Float64(s), nodes, this.scrollProvider())
        this.publishA11yFrom(nodes)
        var i: Int32 = 0
        for (n in nodes) {
            /* 滚动容器：子节点超出视口的部分不画 */
            if (n.clipY0 >= 0 && (n.y + n.height <= n.clipY0 || n.y >= n.clipY1)) {
                i++
                continue
            }
            let px: Int32 = Int32(16.0 * Float64(s) + 0.5)
            let fx = Int32(Float64(n.x) * Float64(s) + 0.5)
            let fy = Int32(Float64(n.y) * Float64(s) + 0.5)
            /* 滚动容器的子节点：交给后端按视口做帧内裁剪（半行会被裁掉，而不是画到容器外） */
            let clippedNode = n.clipY0 >= 0
            if (clippedNode) {
                let cy0 = Int32(Float64(n.clipY0) * Float64(s) + 0.5)
                let cy1 = Int32(Float64(n.clipY1) * Float64(s) + 0.5)
                fb.clip(0, cy0, w, cy1 - cy0)
            }
            match (n.kind) {
                case 0 =>
                    fb.text(fx, fy, px, n.label, UInt32(0xFFE8EEF7))
                case 1 =>
                    let bw = Int32(Float64(n.width) * Float64(s) + 0.5)
                    let bh = Int32(Float64(n.height) * Float64(s) + 0.5)
                    fb.fillRect(fx, fy, bw, bh, UInt32(0xFF3B6EA5))
                    fb.fillRect(fx, fy, bw, 2, UInt32(0xFF7FB3E8))
                    let tw = Int32(textWidth(n.label, 16.0) * Float64(s) + 0.5)
                    let th = Int32(textHeight(16.0) * Float64(s) + 0.5)
                    fb.text(fx + (bw - tw) / 2, fy + (bh - th) / 2, px, n.label, UInt32(0xFFF2F5F9))
                case 4 =>
                    let box = Int32(20.0 * Float64(s) + 0.5)
                    fb.fillRect(fx, fy, box, box, if (n.label.size >= 0) { UInt32(0xFF1B2230) } else { UInt32(0xFF1B2230) })
                    fb.fillRect(fx, fy, box, Int32(1.0 * Float64(s)), UInt32(0xFF6B7A92))
                    fb.fillRect(fx, fy + box - Int32(1.0 * Float64(s)), box, Int32(1.0 * Float64(s)), UInt32(0xFF6B7A92))
                    fb.fillRect(fx, fy, Int32(1.0 * Float64(s)), box, UInt32(0xFF6B7A92))
                    fb.fillRect(fx + box - Int32(1.0 * Float64(s)), fy, Int32(1.0 * Float64(s)), box, UInt32(0xFF6B7A92))
                    let checkedNow = this.checked
                    if (checkedNow) {
                        fb.fillRect(fx + Int32(5.0 * Float64(s)), fy + Int32(5.0 * Float64(s)),
                                    box - Int32(10.0 * Float64(s)), box - Int32(10.0 * Float64(s)), UInt32(0xFF8AB4D0))
                    }
                    fb.text(fx + box + Int32(8.0 * Float64(s)), fy + Int32(1.0 * Float64(s)), px, n.label, UInt32(0xFFDCE6F2))
                case 3 =>
                    let bw3 = Int32(Float64(n.width) * Float64(s) + 0.5)
                    let bh3 = Int32(Float64(n.height) * Float64(s) + 0.5)
                    fb.fillRect(fx, fy, bw3, bh3, UInt32(0xFF151A24))
                    fb.fillRect(fx, fy, bw3, Int32(2.0 * Float64(s)), UInt32(0xFF3A4556))
                    fb.fillRect(fx, fy + bh3 - Int32(2.0 * Float64(s)), bw3, Int32(2.0 * Float64(s)), UInt32(0xFF3A4556))
                    let pad3 = 8.0
                    let tx3 = fx + Int32(pad3 * Float64(s))
                    let ty3 = fy + Int32(6.0 * Float64(s))
                    /* 折行宽度取「节点内宽」（左右各 8 的内边距），与点击定位保持一致 */
                    let innerW3 = Float64(n.width) - pad3 * 2.0
                    let lines3 = this.inputLines(innerW3)
                    let lineH3 = textHeight(16.0)
                    /* 盒高 = 3 行 + 上下各 6 的内边距；布局可能把高度压小，这里只扣顶部内边距，
                     * 保证 3 行都画得出来、底部不留空行（V55）。 */
                    var visible3 = Int32((Float64(n.height) - 6.0) / lineH3)
                    if (visible3 < 1) { visible3 = 1 }
                    let maxScroll3: Int32 = if (lines3.size > Int64(visible3)) { Int32(lines3.size) - visible3 } else { Int32(0) }
                    if (this.scrollLine > maxScroll3) { this.scrollLine = maxScroll3 }
                    if (this.scrollLine < 0) { this.scrollLine = 0 }
                    /* 只画 [scrollLine, scrollLine+visible3) 的行：滚轮滚动后越界的文字/光标
                     * 必须裁掉，否则会画到输入框外面（V55）。 */
                    let first3 = this.scrollLine
                    let last3 = first3 + visible3
                    if (this.focusIsInput()) {
                        let sa = if (this.anchor < this.caret) { this.anchor } else { this.caret }
                        let sb = if (this.anchor < this.caret) { this.caret } else { this.anchor }
                        if (sa != sb) {
                            var li: Int32 = 0
                            for (ln in lines3) {
                                let ls = ln.start
                                let le = ln.start + Int32(ln.text.size)
                                let x1s = if (sa > ls) { sa } else { ls }
                                let x2s = if (sb < le) { sb } else { le }
                                if (x1s < x2s && li >= first3 && li < last3) {
                                    let w1 = textWidth(this.substring(ln.start, x1s), 16.0)
                                    let w2 = textWidth(this.substring(ln.start, x2s), 16.0)
                                    let ly = ty3 + Int32((Float64(li - first3) * lineH3) * Float64(s))
                                    fb.fillRect(tx3 + Int32(w1 * Float64(s)), ly, Int32((w2 - w1) * Float64(s) + 0.5), Int32(lineH3 * Float64(s)), UInt32(0xFF4A90D9))
                                }
                                li++
                            }
                        }
                    }
                    var li2: Int32 = 0
                    for (ln in lines3) {
                        if (ln.text.size > 0 && li2 >= first3 && li2 < last3) {
                            let ly = ty3 + Int32((Float64(li2 - first3) * lineH3) * Float64(s))
                            fb.text(tx3, ly, px, ln.text, UInt32(0xFFDCE6F2))
                        }
                        li2++
                    }
                    let pre3 = this.preeditText()
                    if (pre3.size > 0 && lines3.size > 0) {
                        let lastIdx = Int32(lines3.size) - 1
                        if (lastIdx >= first3 && lastIdx < last3) {
                            let baseW = lines3[Int64(lastIdx)].width
                            let room = innerW3 - baseW - 2.0
                            let shown = this.fitText(pre3, 16.0, room)
                            if (shown.size > 0) {
                                let ly = ty3 + Int32((Float64(lastIdx - first3) * lineH3) * Float64(s))
                                fb.text(tx3 + Int32(baseW * Float64(s)), ly, px, shown, UInt32(0xFF93A6BE))
                            }
                        }
                    }
                    if (this.focusIsInput() && this.caretOn) {
                        let cl3 = this.caretLine(lines3)
                        if (cl3 >= first3 && cl3 < last3) {
                            let ln3 = lines3[Int64(cl3)]
                            var colW = textWidth(this.substring(ln3.start, this.caret), 16.0)
                            let maxW3 = innerW3 - 2.0
                            if (colW > maxW3) { colW = maxW3 }
                            if (colW < 0.0) { colW = 0.0 }
                            let ly = ty3 + Int32((Float64(cl3 - first3) * lineH3) * Float64(s))
                            fb.fillRect(tx3 + Int32(colW * Float64(s)), ly, Int32(2.0 * Float64(s)), Int32(lineH3 * Float64(s)), UInt32(0xFFDCE6F2))
                        }
                    }
                case 5 =>
                    let bw5 = Int32(Float64(n.width) * Float64(s) + 0.5)
                    let cy5 = fy + Int32(Float64(n.height) * 0.5 * Float64(s))
                    let trackH = Int32(4.0 * Float64(s))
                    fb.fillRect(fx, cy5 - trackH / 2, bw5, trackH, UInt32(0xFF3A4556))
                    let filled = Int32(Float64(bw5) * this.ratio + 0.5)
                    fb.fillRect(fx, cy5 - trackH / 2, filled, trackH, UInt32(0xFF5B8DB8))
                    let knob = Int32(12.0 * Float64(s))
                    fb.fillRect(fx + filled - knob / 2, cy5 - knob / 2, knob, knob, UInt32(0xFFDCE6F2))
                    fb.text(fx + bw5 + Int32(8.0 * Float64(s)), cy5 - Int32(8.0 * Float64(s)), px, n.label, UInt32(0xFFDCE6F2))
                case 6 =>
                    /* 虚拟化列表：只画 [first, first+rows) 这些行，其余行不参与绘制 */
                    let bw6 = Int32(Float64(n.width) * Float64(s) + 0.5)
                    let bh6 = Int32(Float64(n.height) * Float64(s) + 0.5)
                    let rowH6 = Int32(28.0 * Float64(s) + 0.5)
                    fb.fillRect(fx, fy, bw6, bh6, UInt32(0xFF161C28))
                    fb.fillRect(fx, fy, bw6, Int32(1.0 * Float64(s)), UInt32(0xFF3A4556))
                    let first = this.listFirstRow(n)
                    let total = Int32(n.items.size)
                    var r: Int32 = 0
                    while (r < n.rows) {
                        let idx = first + r
                        if (idx >= total) { break }
                        let ry = fy + r * rowH6
                        if (idx == n.sel) {
                            fb.fillRect(fx + 1, ry, bw6 - 2, rowH6, UInt32(0xFF2B5A8C))
                        }
                        let textY = ry + (rowH6 - Int32(textHeight(16.0) * Float64(s) + 0.5)) / 2
                        fb.text(fx + Int32(8.0 * Float64(s)), textY, px, n.items[Int64(idx)], UInt32(0xFFDCE6F2))
                        r++
                    }
                    /* 滚动条：总项数 > 可见行数时才画指示条 */
                    if (total > n.rows) {
                        let trackW = Int32(4.0 * Float64(s))
                        let trackX = fx + bw6 - trackW - Int32(2.0 * Float64(s))
                        fb.fillRect(trackX, fy + 2, trackW, bh6 - 4, UInt32(0xFF232A38))
                        let maxScroll: Int32 = if (total > n.rows) { total - n.rows } else { Int32(1) }
                        let thumbH = Int32(Float64(bh6 - 4) * Float64(n.rows) / Float64(total))
                        let thumbY = fy + 2 + Int32(Float64(bh6 - 4 - thumbH) * Float64(first) / Float64(maxScroll))
                        fb.fillRect(trackX, thumbY, trackW, thumbH, UInt32(0xFF5B8DB8))
                    }
                case 9 =>
                    /* 表格：表头固定，数据行只画可见区间 */
                    let bw9 = Int32(Float64(n.width) * Float64(s) + 0.5)
                    let bh9 = Int32(Float64(n.height) * Float64(s) + 0.5)
                    let rowH9 = Int32(26.0 * Float64(s) + 0.5)
                    let headH9 = rowH9
                    fb.fillRect(fx, fy, bw9, bh9, UInt32(0xFF161C28))
                    fb.fillRect(fx, fy, bw9, headH9, UInt32(0xFF1B2230))
                    let cols9 = Int32(n.headers.size)
                    let colW9: Int32 = if (cols9 > 0) { bw9 / Int32(cols9) } else { bw9 }
                    var c9: Int32 = 0
                    while (c9 < cols9) {
                        let cx9 = fx + c9 * colW9
                        let fit9 = this.fitText(n.headers[Int64(c9)], 16.0, Float64(colW9) / Float64(s) - 12.0)
                        fb.text(cx9 + Int32(8.0 * Float64(s)), fy + Int32(4.0 * Float64(s)), px, fit9, UInt32(0xFF9FB3C8))
                        if (c9 > 0) {
                            fb.fillRect(cx9, fy, Int32(1.0 * Float64(s)), bh9, UInt32(0xFF232A38))
                        }
                        c9++
                    }
                    fb.fillRect(fx, fy + headH9, bw9, Int32(1.0 * Float64(s)), UInt32(0xFF3A4556))
                    let first9 = this.tableFirstRow(n)
                    let total9 = Int32(n.tableRows.size)
                    var r9: Int32 = 0
                    while (r9 < n.rows) {
                        let idx9 = first9 + r9
                        if (idx9 >= total9) { break }
                        let ry9 = fy + headH9 + r9 * rowH9
                        if (idx9 == n.sel) {
                            fb.fillRect(fx + 1, ry9, bw9 - 2, rowH9, UInt32(0xFF2B5A8C))
                        } else if (r9 % 2 == 1) {
                            fb.fillRect(fx + 1, ry9, bw9 - 2, rowH9, UInt32(0xFF1A2130))
                        }
                        let rowVals9 = n.tableRows[Int64(idx9)]
                        var c9b: Int32 = 0
                        while (c9b < cols9) {
                            let cell9: String = if (Int64(c9b) < Int64(rowVals9.size)) { rowVals9[Int64(c9b)] } else { "" }
                            let fitCell = this.fitText(cell9, 16.0, Float64(colW9) / Float64(s) - 12.0)
                            let ty9 = ry9 + (rowH9 - Int32(textHeight(16.0) * Float64(s) + 0.5)) / 2
                            fb.text(fx + c9b * colW9 + Int32(8.0 * Float64(s)), ty9, px, fitCell, UInt32(0xFFDCE6F2))
                            c9b++
                        }
                        r9++
                    }
                    if (total9 > n.rows) {
                        let trkW9 = Int32(4.0 * Float64(s))
                        let trkX9 = fx + bw9 - trkW9 - Int32(2.0 * Float64(s))
                        let trkY9 = fy + headH9 + Int32(2.0 * Float64(s))
                        let trkH9 = bh9 - headH9 - Int32(4.0 * Float64(s))
                        fb.fillRect(trkX9, trkY9, trkW9, trkH9, UInt32(0xFF232A38))
                        let maxS9: Int32 = if (total9 > n.rows) { total9 - n.rows } else { Int32(1) }
                        let thumbH9 = Int32(Float64(trkH9) * Float64(n.rows) / Float64(total9))
                        let thumbY9 = trkY9 + Int32(Float64(trkH9 - thumbH9) * Float64(first9) / Float64(maxS9))
                        fb.fillRect(trkX9, thumbY9, trkW9, thumbH9, UInt32(0xFF5B8DB8))
                    }
                case 10 =>
                    /* 下拉框：边框 + 当前值 + 展开箭头；候选列表在 drawSelectPopup 里叠加绘制 */
                    let bw10 = Int32(Float64(n.width) * Float64(s) + 0.5)
                    let bh10 = Int32(Float64(n.height) * Float64(s) + 0.5)
                    fb.fillRect(fx, fy, bw10, bh10, UInt32(0xFF151A24))
                    let border10 = if (this.selectOpen && this.focusIsSelect()) { UInt32(0xFFFFD166) } else { UInt32(0xFF3A4556) }
                    let bt10 = Int32(1.5 * Float64(s))
                    let bw10b: Int32 = if (bt10 > 0) { bt10 } else { 1 }
                    fb.fillRect(fx, fy, bw10, bw10b, border10)
                    fb.fillRect(fx, fy + bh10 - bw10b, bw10, bw10b, border10)
                    fb.fillRect(fx, fy, bw10b, bh10, border10)
                    fb.fillRect(fx + bw10 - bw10b, fy, bw10b, bh10, border10)
                    let cur10: String = if (n.sel >= 0 && Int64(n.sel) < Int64(n.options.size)) { n.options[Int64(n.sel)] } else { "" }
                    let ty10 = fy + (bh10 - Int32(textHeight(16.0) * Float64(s) + 0.5)) / 2
                    let fit10 = this.fitText(cur10, 16.0, Float64(n.width) - 26.0)
                    fb.text(fx + Int32(8.0 * Float64(s)), ty10, px, fit10, UInt32(0xFFDCE6F2))
                    let ax10 = fx + bw10 - Int32(16.0 * Float64(s))
                    let ay10 = fy + bh10 / 2 - Int32(2.0 * Float64(s))
                    var k10: Int32 = 0
                    while (k10 < 4) {
                        let rowW = Int32(8.0 * Float64(s)) - k10 * Int32(2.0 * Float64(s))
                        fb.fillRect(ax10 + k10 * Int32(1.0 * Float64(s)), ay10 + k10 * Int32(2.0 * Float64(s)), rowW, Int32(2.0 * Float64(s)), UInt32(0xFF9FB3C8))
                        k10 = k10 + 1
                    }
                    if (n.expanded) {
                        this.selPopupX = Float32(n.x)
                        this.selPopupY = Float32(n.y + n.height + 2)
                        this.selPopupW = Float32(n.width)
                    }
                case 7 =>
                    /* 多行编辑区：只画 [scroll, scroll+rows) 的可见行 */
                    let bw7 = Int32(Float64(n.width) * Float64(s) + 0.5)
                    let bh7 = Int32(Float64(n.height) * Float64(s) + 0.5)
                    let pad7 = 8.0
                    let lineH7 = textHeight(16.0)
                    let tx7 = fx + Int32(pad7 * Float64(s))
                    let ty7 = fy + Int32(pad7 * Float64(s))
                    fb.fillRect(fx, fy, bw7, bh7, UInt32(0xFF151A24))
                    fb.fillRect(fx, fy, bw7, Int32(2.0 * Float64(s)), UInt32(0xFF3A4556))
                    fb.fillRect(fx, fy + bh7 - Int32(2.0 * Float64(s)), bw7, Int32(2.0 * Float64(s)), UInt32(0xFF3A4556))
                    let wrapRaw7 = Float64(n.width) - pad7 * 2.0 - 6.0
                    let wrap7 = if (wrapRaw7 > 80.0) { wrapRaw7 } else { 458.0 }
                    let lines7 = this.taLines(wrap7)
                    let rows7: Int32 = if (this.taRows > 0) { this.taRows } else { Int32(1) }
                    let maxS7: Int32 = if (Int32(lines7.size) > rows7) { Int32(lines7.size) - rows7 } else { Int32(0) }
                    if (this.taScroll > maxS7) { this.taScroll = maxS7 }
                    if (this.taScroll < 0) { this.taScroll = 0 }
                    let first7 = this.taScroll
                    let last7 = first7 + rows7
                    let focused7 = this.focusIsTextArea()
                    if (focused7) {
                        let (sa7, sb7) = this.taSelRange()
                        if (sa7 != sb7) {
                            var li: Int32 = 0
                            for (ln in lines7) {
                                let ls = ln.start
                                let le = ln.start + Int32(ln.text.size)
                                let x1 = if (sa7 > ls) { sa7 } else { ls }
                                let x2 = if (sb7 < le) { sb7 } else { le }
                                if (x1 < x2 && li >= first7 && li < last7) {
                                    let w1 = textWidth(this.taSubstring(ln.start, x1), 16.0)
                                    let w2 = textWidth(this.taSubstring(ln.start, x2), 16.0)
                                    let ly7 = ty7 + Int32((Float64(li - first7) * lineH7) * Float64(s))
                                    fb.fillRect(tx7 + Int32(w1 * Float64(s)), ly7, Int32((w2 - w1) * Float64(s) + 0.5), Int32(lineH7 * Float64(s)), UInt32(0xFF4A90D9))
                                }
                                li++
                            }
                        }
                    }
                    if (lines7.size == 1 && lines7[0].text.size == 0 && n.label.size > 0) {
                        fb.text(tx7, ty7, px, n.label, UInt32(0xFF6B7A92))
                    }
                    var li7: Int32 = 0
                    for (ln in lines7) {
                        if (ln.text.size > 0 && li7 >= first7 && li7 < last7) {
                            let ly7 = ty7 + Int32((Float64(li7 - first7) * lineH7) * Float64(s))
                            fb.text(tx7, ly7, px, ln.text, UInt32(0xFFDCE6F2))
                        }
                        li7++
                    }
                    if (focused7 && this.caretOn) {
                        let cl7 = this.taLineOf(lines7)
                        if (cl7 >= first7 && cl7 < last7) {
                            let ln7 = lines7[Int64(cl7)]
                            let col7 = this.taCaret - ln7.start
                            let prefix7 = this.taSubstring(ln7.start, ln7.start + col7)
                            let cx7 = tx7 + Int32(textWidth(prefix7, 16.0) * Float64(s))
                            let cy7 = ty7 + Int32((Float64(cl7 - first7) * lineH7) * Float64(s))
                            fb.fillRect(cx7, cy7, Int32(2.0 * Float64(s)), Int32(lineH7 * Float64(s)), UInt32(0xFFDCE6F2))
                        }
                    }
                    if (Int32(lines7.size) > rows7) {
                        let trkW = Int32(4.0 * Float64(s))
                        let trkX = fx + bw7 - trkW - Int32(2.0 * Float64(s))
                        fb.fillRect(trkX, fy + 2, trkW, bh7 - 4, UInt32(0xFF232A38))
                        let thumbH = Int32(Float64(bh7 - 4) * Float64(rows7) / Float64(lines7.size))
                        let thumbY = fy + 2 + Int32(Float64(bh7 - 4 - thumbH) * Float64(first7) / Float64(maxS7))
                        fb.fillRect(trkX, thumbY, trkW, thumbH, UInt32(0xFF5B8DB8))
                    }
                case 8 =>
                    /* 滚动容器：背景 + 右侧滚动条；子节点各自按 clip 绘制 */
                    let bw8 = Int32(Float64(n.width) * Float64(s) + 0.5)
                    let bh8 = Int32(Float64(n.height) * Float64(s) + 0.5)
                    fb.fillRect(fx, fy, bw8, bh8, UInt32(0xFF121722))
                    let contentH: Int32 = if (n.sel > n.height) { n.sel } else { Int32(1) }
                    if (n.sel > n.height) {
                        let trkW = Int32(4.0 * Float64(s))
                        let trkX = fx + bw8 - trkW - Int32(2.0 * Float64(s))
                        fb.fillRect(trkX, fy + 2, trkW, bh8 - 4, UInt32(0xFF232A38))
                        let maxOff: Int32 = if (contentH > n.height) { contentH - n.height } else { Int32(1) }
                        let thumbH = Int32(Float64(bh8 - 4) * Float64(n.height) / Float64(contentH))
                        let thumbY = fy + 2 + Int32(Float64(bh8 - 4 - thumbH) * Float64(this.scrollY) / Float64(maxOff))
                        fb.fillRect(trkX, thumbY, trkW, thumbH, UInt32(0xFF5B8DB8))
                    }
                case _ => ()
            }
            if (this.focusIdx >= 0) {
                var bi: Int32 = 0
                for (nn in nodes) {
                    if (nn.kind == 1 || nn.kind == 3) {
                        if (bi == this.focusIdx) {
                            let bx = Int32(Float64(nn.x) * Float64(s) + 0.5)
                            let by = Int32(Float64(nn.y) * Float64(s) + 0.5)
                            let bwid = Int32(Float64(nn.width) * Float64(s) + 0.5)
                            let bhei = Int32(Float64(nn.height) * Float64(s) + 0.5)
                            fb.fillRect(bx - 2, by - 2, bwid + 4, 2, UInt32(0xFFFFD166))
                            fb.fillRect(bx - 2, by + bhei, bwid + 4, 2, UInt32(0xFFFFD166))
                        }
                        bi++
                    }
                }
            }
            if (clippedNode) {
                fb.clearClip()
            }
        }
        this.drawSelectPopup(fb, s)
    }

    /*
     * 阻塞式主循环：内部调用 cw_app_run，直到窗口关闭。
     * 返回进程退出码；只允许调用一次，返回后 App 不可再用（§3.5）。
     */
    public func run(): Int64 {
        this.runLock.lock()
        try {
            if (this.ran) {
                println("[cangwu] run() called twice; second call ignored")
                return Int64(this.exitCode)
            }
            this.ran = true
        } finally {
            this.runLock.unlock()
        }
        this.exitCode = runApp(this.token)
        this.closed.store(true)
        // 停渲染线程：投退出哨兵并给它一个短暂的收尾窗口，避免进程拖着空闲线程退出
        this.renderQ.add(RenderJob(0, 0, 1.0, true))
        var waited = 0
        while (!this.rendererDone.load() && waited < 400) {
            sleep(Duration.millisecond * 5)
            waited++
        }
        destroyApp(this.token)
        /* 验证 destroy 后的 ABI 语义：任何投递都应返回 CW_ERR_CLOSED(-1)，而不是含糊的 INVALID */
        let rc = postAfterCloseProbe(this.token)
        println("[closed-check] post after destroy rc=${rc}")
        return Int64(this.exitCode)
    }

    public func isClosed(): Bool {
        return this.closed.load()
    }

    /* 线程安全：入命令队列并唤醒 C UI 线程，不在调用线程执行 UI 操作 */
    public func close(): Unit {
        if (!this.closed.load()) {
            postClose(this.token)
        }
    }

    /* 输入法内联预编辑开关（默认关闭）。
     * 关闭时（默认）中文等组合输入直接经 TEXT 事件上屏，候选窗由输入法自己绘制，
     * 界面不需要额外处理；开启后平台层会把预编辑串经 IME_PREEDIT 事件上报，
     * 由输入框以内联方式显示（Linux/X11 支持；Win32 由系统输入法窗口负责，调用不报错但无变化）。 */
    public func setImePreedit(enabled: Bool): Unit {
        this.preeditEnabled = enabled
        if (!this.closed.load()) {
            postImePreedit(this.token, enabled)
        }
    }

    public func imePreeditEnabled(): Bool {
        return this.preeditEnabled
    }

    /* 写入系统剪贴板（UTF-8）。X11 侧在下一轮事件分发生效，Win32 立即生效。 */
    public func copyToClipboard(text: String): Unit {
        let st = setClipboardText(text)
        println("[clipboard] set len=${text.size} st=${st}")
    }

    /* 读取系统剪贴板；空剪贴板或平台不可用时返回 ""。 */
    public func clipboardString(): String {
        return clipboardText()
    }

    /* ---- 虚拟化列表 API ---- */

    /* 注入自定义视图：之后每次布局/绘制都用它派生元素树（传 None 可恢复内置演示页） */
    public func setView(f: Option<() -> Element>): Unit {
        this.customView = f
        this.requestRedraw()
    }

    /* 设置列表数据（全量保存，只有可见行参与绘制）与可见行数 */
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
    public func requestRedraw(): Unit {
        this.sizeLock.lock()
        this.fullDirty = true
        this.sizeLock.unlock()
        this.dirty.store(true)
        if (!this.closed.load()) {
            postRedraw(this.token)
        }
    }

    /* 局部重绘：坐标/尺寸为 DIP，内部换算为物理像素并合并 */
    public func requestRedrawRect(x: Float32, y: Float32, w: Float32, h: Float32): Unit {
        this.sizeLock.lock()
        try {
            if (this.fullDirty) { return }
            let s = this.renderScale
            let px = Int32(x * s)
            let py = Int32(y * s)
            let pw = Int32(w * s)
            let ph = Int32(h * s)
            if (this.dW <= 0) {
                this.dX = px; this.dY = py; this.dW = pw; this.dH = ph
            } else {
                let x0 = if (px < this.dX) { px } else { this.dX }
                let y0 = if (py < this.dY) { py } else { this.dY }
                let x1a = this.dX + this.dW
                let x1b = px + pw
                let y1a = this.dY + this.dH
                let y1b = py + ph
                let x1 = if (x1a > x1b) { x1a } else { x1b }
                let y1 = if (y1a > y1b) { y1a } else { y1b }
                this.dX = x0; this.dY = y0; this.dW = x1 - x0; this.dH = y1 - y0
            }
        } finally {
            this.sizeLock.unlock()
        }
        this.dirty.store(true)
        if (!this.closed.load()) { postRedraw(this.token) }
    }

    /* 事件线程收到 Redraw 后：把「画一帧」交给渲染线程（不阻塞 C UI 线程） */
    private func requestRender(): Unit {
        this.enqueueRender()
    }

    public func displayScale(): Float32 {
        return displayScale(this.token)
    }

    public func windowSize(): (Int32, Int32) {
        this.sizeLock.lock()
        try {
            return (this.renderW, this.renderH)
        } finally {
            this.sizeLock.unlock()
        }
    }
}










































































