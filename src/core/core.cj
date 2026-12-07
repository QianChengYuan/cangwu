package cangwu.core

import std.collection.*
import cangwu.ffi.measureTextC

/*
 * cangwu.core —— 无平台依赖的纯逻辑层（设计文档 §2.1）
 * 依赖约束：只依赖标准库与 cangwu.ffi（后者仅用于文本度量与事件 struct 镜像）。
 */

public class WindowSpec {
    public let title: String
    public let width: Float64
    public let height: Float64
    public let resizable: Bool

    public init(title!: String = "", width!: Float64 = 800.0,
                height!: Float64 = 600.0, resizable!: Bool = true) {
        this.title = title
        this.width = width
        this.height = height
        this.resizable = resizable
    }
}

/*
 * 事件种类（设计文档 §4：ADT + 模式匹配建模事件）。
 * 与 native/include/cw/abi.h 的 CW_EV_* 数值一一对应；fromRaw 是 ABI→ADT 的唯一转换点。
 */
public enum EventKind {
    | WindowClose
    | WindowResize
    | PointerButton
    | PointerButtonUp
    | PointerMove
    | PointerWheel
    | Key
    | KeyUp
    | Text
    | ImePreedit
    | Redraw
    | Quit
    | Unknown(UInt32)

    public static func fromRaw(raw: UInt32): EventKind {
        match (raw) {
            case 1 => WindowClose
            case 2 => WindowResize
            case 10 => PointerMove
            case 11 => PointerButton
            case 12 => PointerWheel
            case 13 => PointerButtonUp
            case 20 => Key
            case 22 => ImePreedit
            case 21 => Text
            case 23 => KeyUp
            case 24 => Redraw
            case 99 => Quit
            case _ => Unknown(raw)
        }
    }
}

/* 状态单元：MVP 只提供经显式 update 的容器，订阅/失效留到 Phase 2（§3.3） */
public class State<T> {
    private var current: T

    public init(initial: T) {
        this.current = initial
    }

    public prop value: T {
        get() {
            return current
        }
    }

    public func update(f: (T) -> T): Unit {
        current = f(current)
    }
}

/* 指针按钮（与 CW_BTN_* 位对应；Other 兜底未知按钮，保证前向兼容） */
public enum PointerButton {
    | Left
    | Right
    | Middle
    | Other(UInt32)

    public static func fromFlags(flags: UInt32): PointerButton {
        match (flags) {
            case 1 => Left
            case 2 => Middle
            case 4 => Right
            case _ => Other(flags)
        }
    }
}

/* 一次指针事件：坐标为逻辑像素（DIP），由 C 层按 DPI 换算后写入 fx/fy */
public struct PointerEvent {
    public let x: Float32
    public let y: Float32
    public let button: PointerButton

    public init(x!: Float32, y!: Float32, button!: PointerButton) {
        this.x = x
        this.y = y
        this.button = button
    }
}

/* 一次键盘事件：vk 是平台虚拟键码（MVP 透传 Win32 VK），modifiers 位与 CW_MOD_* 对应 */
public struct KeyEvent {
    public let vk: Int32
    public let modifiers: UInt32
    public let down: Bool

    public init(vk!: Int32, modifiers!: UInt32, down!: Bool) {
        this.vk = vk
        this.modifiers = modifiers
        this.down = down
    }

    public func ctrl(): Bool {
        return (this.modifiers & 0x2) != 0
    }

    public func shift(): Bool {
        return (this.modifiers & 0x1) != 0
    }

    public func alt(): Bool {
        return (this.modifiers & 0x4) != 0
    }
}

/* ---- 元素树与布局（Phase 1：手写 builder；宏 DSL 见设计文档 §4.3） ----
 *
 * Element 是 ADT：组件种类用构造器表达，模式匹配做布局/命中/绘制分支；
 * 这是 §4.1「用 ADT + 模式匹配建模组件树」的最小落地。
 */
public enum Element {
    | Column(Array<Element>, Float64, Float64)
    | Row(Array<Element>, Float64, Float64)
    | Text(String)
    | TextInput(String, String, Int32, Bool, Bool)  /* value / placeholder / maxLength(0=不限) / password / readOnly */
    | Button(String, () -> Unit, Bool)  /* label / onClick / enabled */
    | Spacer(Float32)
    | Checkbox(String, Bool, (Bool) -> Unit, Bool)
    | Slider(String, Float64, (Float64) -> Unit)
    /* 带范围的滑块：值 / 最小值 / 最大值 / 步长；拖动与方向键都按步长吸附 */
    | RangeSlider(String, Float64, Float64, Float64, Float64, (Float64) -> Unit, Bool)
    /* 虚拟化列表：只绘制可见行；sel = 当前选中行，scroll = 首行下标，rows = 可见行数 */
    | ListView(Array<String>, Int32, Int32, Int32, (Int32) -> Unit)
    /* 表格：表头 + 行数据；也按行虚拟化，只画可见行 */
    | Table(Array<String>, Array<Array<String>>, Int32, Int32, Int32, (Int32) -> Unit)
    /* 下拉框：选项、当前选中、是否展开 */
    | Select(Array<String>, Int32, Bool, (Int32) -> Unit, Bool)
    /* 多行文本编辑区：placeholder 为空时显示提示文字；编辑状态由界面层持有（同 TextInput） */
    | TextArea(String)
    /* 通用滚动容器：children 按 Column 布局，视口高 height（DIP），scroll 为首行偏移（DIP） */
    | ScrollView(Array<Element>, Float32, Int32)
}

public func column(children: Array<Element>, gap!: Float64 = 16.0,
                   padding!: Float64 = 0.0): Element {
    return Element.Column(children, gap, padding)
}

public func row(children: Array<Element>, gap!: Float64 = 12.0,
                padding!: Float64 = 0.0): Element {
    return Element.Row(children, gap, padding)
}

public func text(s: String): Element {
    return Element.Text(s)
}

public func button(label: String, onClick: () -> Unit, enabled!: Bool = true): Element {
    return Element.Button(label, onClick, enabled)
}

public func textInput(value: String, placeholder!: String = "", maxLength!: Int32 = 0, password!: Bool = false, readOnly!: Bool = false): Element {
    return Element.TextInput(value, placeholder, maxLength, password, readOnly)
}

public func spacer(h: Float32): Element {
    return Element.Spacer(h)
}

public func checkbox(label: String, checked: Bool, onChange: (Bool) -> Unit, enabled!: Bool = true): Element {
    return Element.Checkbox(label, checked, onChange, enabled)
}

public func slider(label: String, ratio: Float64, onChange: (Float64) -> Unit): Element {
    return Element.Slider(label, ratio, onChange)
}

/* 带范围的滑块：value 会被夹到 [min, max] 并按 step 吸附 */
public func rangeSlider(label: String, value: Float64, min: Float64, max: Float64, step: Float64, onChange: (Float64) -> Unit, enabled!: Bool = true): Element {
    return Element.RangeSlider(label, value, min, max, step, onChange, enabled)
}

/* 虚拟化列表：items 全量保存，但布局/绘制只处理 [scroll, scroll+rows) 区间 */
public func listView(items: Array<String>, selected: Int32, rows: Int32, onSelect: (Int32) -> Unit): Element {
    return Element.ListView(items, selected, 0, rows, onSelect)
}

/* 表格：columns 为表头，rows 为二维行数据 */
public func table(headers: Array<String>, rows: Array<Array<String>>, selected: Int32, visibleRows: Int32, onSelect: (Int32) -> Unit): Element {
    return Element.Table(headers, rows, selected, 0, visibleRows, onSelect)
}

/* 下拉框：options 为候选，expanded=true 时展开候选列表 */
public func select(options: Array<String>, selected: Int32, expanded: Bool, onSelect: (Int32) -> Unit, enabled!: Bool = true): Element {
    return Element.Select(options, selected, expanded, onSelect, enabled)
}

public func textArea(placeholder: String): Element {
    return Element.TextArea(placeholder)
}

public func scrollView(children: Array<Element>, height: Float32): Element {
    return Element.ScrollView(children, height, 0)
}

/* 布局节点：渲染/命中测试共享（坐标与尺寸均为 DIP） */
public class LayoutNode {
    public var x: Int32 = 0
    public var y: Int32 = 0
    public var width: Int32 = 0
    public var height: Int32 = 0
    public var label: String = ""
    public var kind: Int32 = 0          /* 0 文本 / 1 按钮 / 2 容器 / 3 输入框 / 4 复选框 / 5 滑块 / 6 列表 / 7 多行编辑区 / 8 滚动容器 / 9 表格 / 10 下拉框 */
    public var onClick: Option<() -> Unit> = None
    /* 列表专用：items 全量、sel 选中行、scroll 首行、rows 可见行数 */
    public var items: Array<String> = Array<String>()
    public var headers: Array<String> = Array<String>()
    public var tableRows: Array<Array<String>> = Array<Array<String>>()
    public var options: Array<String> = Array<String>()
    public var expanded: Bool = false
    /* 禁用态（按钮/复选框/下拉框）：变灰且不响应点击 */
    public var enabled: Bool = true
    public var readOnly: Bool = false
    /* RangeSlider 用：当前值 / 最小 / 最大 / 步长 */
    public var value: Float64 = 0.0
    public var minValue: Float64 = 0.0
    public var maxValue: Float64 = 1.0
    public var step: Float64 = 0.0
    public var onRange: Option<(Float64) -> Unit> = None
    /* 输入框：占位提示、最大字符数（0=不限）、密码掩码 */
    public var placeholder: String = ""
    public var maxLength: Int32 = 0
    public var password: Bool = false
    /* 裁剪矩形（DIP，供滚动容器裁剪子节点；-1 表示不裁剪） */
    public var clipY0: Int32 = -1
    public var clipY1: Int32 = -1
    public var sel: Int32 = -1
    public var scroll: Int32 = 0
    public var rows: Int32 = 0
    public var onSelect: Option<(Int32) -> Unit> = None
}

/* 当前 DPI 缩放；由 ui 在创建/收到 DPI 变化时写入，用于把 DIP 字号换算成物理像素度量。 */
public var gMeasureScale: Float32 = 1.0

/* 优先用 C 侧 GDI 实测宽度；失败时退回估算（ASCII 0.55em、其他 1.0em）。 */
public func measureText(s: String, px: Float64): Float64 {
    if (gMeasureScale > 0.01 && !s.isEmpty()) {
        let pxPhys = Int32(px * Float64(gMeasureScale) + 0.5)
        let w = measureTextC(s, pxPhys)
        if (w > 0) {
            return Float64(w) / Float64(gMeasureScale)
        }
    }
    var w: Float64 = 0.0
    for (r in s.runes()) {
        let cp = UInt32(r)
        if (cp < 0x80) {
            w += px * 0.55
        } else {
            w += px
        }
    }
    return w
}

public func textWidth(s: String, px: Float64): Float64 {
    return measureText(s, px)
}

public func textHeight(px: Float64): Float64 {
    return px * 1.3
}

public func measure(el: Element, availW: Float64): (Float64, Float64) {
    match (el) {
        case Text(s) =>
            let w = textWidth(s, 16.0)
            return (if (w > availW) { availW } else { w }, textHeight(16.0))
        case Button(label, _, _) =>
            let w = textWidth(label, 16.0) + 48.0
            let h = textHeight(16.0) + 20.0
            return (if (w > availW) { availW } else { w }, h)
        case TextInput(_, _, _, _, _) =>
            let w = if (280.0 > availW) { availW } else { 280.0 }
            return (w, textHeight(16.0) * 3.0 + 12.0)
        case Spacer(h) => return (0.0, Float64(h))
        case Checkbox(label, _, _, _) => let th = textHeight(16.0)
            return (32.0 + textWidth(label, 16.0), if (th > 20.0) { th } else { 20.0 })
        case Slider(label, _, _) =>
            return (240.0 + textWidth(label, 16.0), 36.0)
        case RangeSlider(label, _, _, _, _, _, _) =>
            return (240.0 + textWidth(label, 16.0), 36.0)
        case ListView(_, _, _, rows, _) =>
            let w = if (360.0 > availW) { availW } else { 360.0 }
            return (w, Float64(rows) * 28.0 + 2.0)
        case Table(headers, rows, _, _, visibleRows, _) =>
            let w = if (560.0 > availW) { availW } else { 560.0 }
            let rowCount = if (Int64(visibleRows) < Int64(rows.size)) { visibleRows } else { Int32(rows.size) }
            return (w, Float64(rowCount + Int32(1)) * 26.0 + 2.0)
        case Select(options, _, _, _, _) =>
            var ow = 0.0
            for (o in options) {
                let w = textWidth(o, 16.0)
                if (w > ow) { ow = w }
            }
            let w = if (ow + 48.0 > availW) { availW } else { ow + 48.0 }
            return (w, 30.0)
        case TextArea(_) =>
            let w = if (480.0 > availW) { availW } else { 480.0 }
            return (w, textHeight(16.0) * 10.0 + 16.0)
        case ScrollView(children, height, _) =>
            var cw = 0.0
            for (c in children) {
                let (w0, _) = measure(c, availW)
                if (w0 > cw) { cw = w0 }
            }
            /* 右侧留 6 DIP 给滚动条 */
            return (cw + 6.0, Float64(height))
        case Column(children, gap, pad) =>
            var w: Float64 = 0.0
            var h: Float64 = 0.0
            var first = true
            let innerW = if (availW > pad + pad) { availW - pad - pad } else { 0.0 }
            for (c in children) {
                let (cw, ch) = measure(c, innerW)
                if (cw > w) { w = cw }
                h = h + ch
                if (!first) { h = h + gap }
                first = false
            }
            return (w + pad + pad, h + pad + pad)
        case Row(children, gap, pad) =>
            var w: Float64 = 0.0
            var h: Float64 = 0.0
            var i = 0
            let innerW = if (availW > pad + pad) { availW - pad - pad } else { 0.0 }
            for (c in children) {
                let (cw, ch) = measure(c, innerW)
                if (i > 0) { w = w + gap }
                w = w + cw
                if (ch > h) { h = ch }
                i = i + 1
            }
            return (w + pad + pad, h + pad + pad)
    }
}

/* 递归布局：把整棵树拍平成节点数组（绘制与命中都用它） */
public func layoutTree(el: Element, x: Int32, y: Int32, availW: Float64, out: ArrayList<LayoutNode>): Unit {
    layoutTreeWithScroll(el, x, y, availW, out, { k: Int32, s: Int32 => s })
}

/*
 * 同上，但滚动位置由调用方提供：App 持有滚动状态（拖动滚动条不经过元素树重建
 * 的参数），布局时用这里的回调覆盖元素自带的 scroll，避免「拖动只改了状态、
 * 画面仍按旧 scroll 布局」。
 */
public func layoutTreeWithScroll(el: Element, x: Int32, y: Int32, availW: Float64, out: ArrayList<LayoutNode>, scrollOf: (Int32, Int32) -> Int32): Unit {
    match (el) {
        case Text(s) =>
            let w = textWidth(s, 16.0)
            let h = textHeight(16.0)
            let n = LayoutNode()
            n.x = x
            n.y = y
            n.width = Int32(w + 0.5)
            n.height = Int32(h + 0.5)
            n.label = s
            n.kind = 0
            out.add(n)
        case TextInput(value, ph, maxLen, pwd, ro) =>
            let th = textHeight(16.0)
            let n = LayoutNode()
            n.x = x
            n.y = y
            n.width = Int32(280.0 + 0.5)
            n.height = Int32(th * 3.0 + 12.0 + 0.5)
            n.label = value
            n.kind = 3
            n.placeholder = ph
            n.maxLength = maxLen
            n.password = pwd
            n.readOnly = ro
            out.add(n)
        case Button(label, onClick, en) =>
            let w = textWidth(label, 16.0) + 48.0
            let h = textHeight(16.0) + 20.0
            let n = LayoutNode()
            n.x = x
            n.y = y
            n.width = Int32(w + 0.5)
            n.height = Int32(h + 0.5)
            n.label = label
            n.kind = 1
            n.onClick = Some(onClick)
            n.enabled = en
            out.add(n)
        case Slider(label, _, _) =>
            let n = LayoutNode()
            n.x = x
            n.y = y
            n.width = 240
            n.height = 36
            n.label = label
            n.kind = 5
            out.add(n)
        case RangeSlider(label, val, mn, mx, st, onCh, en) =>
            let n = LayoutNode()
            n.x = x
            n.y = y
            n.width = 240
            n.height = 36
            n.label = label
            n.kind = 11
            n.value = val
            n.minValue = mn
            n.maxValue = mx
            n.step = st
            n.enabled = en
            n.onRange = Some(onCh)
            out.add(n)
        case Checkbox(label, _, onChange, en) =>
            let n = LayoutNode()
            n.x = x
            n.y = y
            n.width = Int32(10.0 + textWidth(label, 16.0) + 0.5)
            n.height = 20
            n.label = label
            n.kind = 4
            n.enabled = en
            out.add(n)
        case ListView(items, sel, scroll, rows, onSelect) =>
            let w = if (360.0 > availW) { availW } else { 360.0 }
            let n = LayoutNode()
            n.x = x
            n.y = y
            n.width = Int32(w + 0.5)
            n.height = Int32(Float64(rows) * 28.0 + 2.0 + 0.5)
            n.label = "${items.size} 项"
            n.kind = 6
            n.items = items
            n.sel = sel
            n.scroll = scrollOf(6, scroll)
            n.rows = rows
            n.onSelect = Some(onSelect)
            out.add(n)
        case Table(headers, rows, sel, scroll, visibleRows, onSelect) =>
            let n = LayoutNode()
            n.x = x
            n.y = y
            n.width = Int32(if (560.0 > availW) { availW } else { 560.0 }) + 0
            n.height = Int32(Float64(visibleRows + Int32(1)) * 26.0 + 2.0 + 0.5)
            n.kind = 9
            n.label = "表格" + " ${rows.size} 行"
            n.headers = headers
            n.tableRows = rows
            n.sel = sel
            n.scroll = scrollOf(9, scroll)
            n.rows = visibleRows
            n.onSelect = Some(onSelect)
            out.add(n)
        case Select(options, sel, expanded, onSelect, en) =>
            var ow = 0.0
            for (o in options) {
                let w2 = textWidth(o, 16.0)
                if (w2 > ow) { ow = w2 }
            }
            let n = LayoutNode()
            n.x = x
            n.y = y
            n.width = Int32(if (ow + 48.0 > availW) { availW } else { ow + 48.0 }) + 0
            n.height = 30
            n.kind = 10
            n.label = "下拉框"
            n.options = options
            n.sel = sel
            n.expanded = expanded
            n.onSelect = Some(onSelect)
            n.enabled = en
            out.add(n)
        case ScrollView(children, height, scroll) =>
            let n = LayoutNode()
            var cw = 0.0
            for (c in children) {
                let (w0, _) = measure(c, availW)
                if (w0 > cw) { cw = w0 }
            }
            n.x = x
            n.y = y
            n.width = Int32(cw + 6.0 + 0.5)
            n.height = Int32(Float64(height) + 0.5)
            n.kind = 8
            n.scroll = scrollOf(8, scroll)
            out.add(n)
            let startIdx = out.size
            var cy = y - n.scroll
            var firstS = true
            for (c in children) {
                if (!firstS) { cy = cy + 16 }
                firstS = false
                layoutTreeWithScroll(c, x, cy, availW, out, scrollOf)
                let (_, ch) = measure(c, availW)
                cy = cy + Int32(ch + 0.5)
            }
            /* 内容高度写进 sel，供滚动条与服务端夹取使用 */
            n.sel = Int32(Float64(cy - y + scroll) + 0.5)
            var k = startIdx
            while (k < out.size) {
                out[k].clipY0 = y
                out[k].clipY1 = y + Int32(Float64(height) + 0.5)
                k++
            }
        case TextArea(placeholder) =>
            let w = if (480.0 > availW) { availW } else { 480.0 }
            let n = LayoutNode()
            n.x = x
            n.y = y
            n.width = Int32(w + 0.5)
            n.height = Int32(textHeight(16.0) * 10.0 + 16.0 + 0.5)
            n.label = placeholder
            n.kind = 7
            out.add(n)
        case Spacer(h) =>
            let n = LayoutNode()
            n.x = x
            n.y = y
            n.width = 0
            n.height = Int32(Float64(h) + 0.5)
            n.kind = 2
            out.add(n)
        case Column(children, gap, pad) =>
            var cy = y + Int32(pad + 0.5)
            var first = true
            let innerW = if (availW > pad + pad) { availW - pad - pad } else { 0.0 }
            for (c in children) {
                if (!first) { cy = cy + Int32(gap + 0.5) }
                first = false
                layoutTreeWithScroll(c, x + Int32(pad + 0.5), cy, innerW, out, scrollOf)
                let (_, ch) = measure(c, innerW)
                cy = cy + Int32(ch + 0.5)
            }
        case Row(children, gap, pad) =>
            var cx = x + Int32(pad + 0.5)
            let innerW = if (availW > pad + pad) { availW - pad - pad } else { 0.0 }
            var first = true
            for (c in children) {
                if (!first) { cx = cx + Int32(gap + 0.5) }
                first = false
                layoutTreeWithScroll(c, cx, y + Int32(pad + 0.5), innerW, out, scrollOf)
                let (cw, _) = measure(c, innerW)
                cx = cx + Int32(cw + 0.5)
            }
    }
}
















