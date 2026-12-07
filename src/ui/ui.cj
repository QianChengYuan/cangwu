package cangwu.ui

import cangwu.core.*
import cangwu.ffi.*
import std.collection.*
import std.collection.concurrent.*
import std.env.getVariable
import std.sync.*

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
    internal let token: UInt64
    internal let closed = AtomicBool(false)
    internal let runLock = Mutex()
    internal var ran: Bool = false
    internal var exitCode: Int32 = 0
    internal var counter: Int64 = 0
    internal var checked: Bool = false
    internal var ratio: Float64 = 0.35
    /* 主题：默认值与原先硬编码颜色一致，设置后重绘生效 */
    internal var theme: Theme = Theme()
    internal var layoutCache = ArrayList<LayoutNode>()
    internal var layoutW: Int32 = -1
    internal var layoutS: Float32 = -1.0
    internal let dirty = AtomicBool(true)
    internal var fullDirty: Bool = true
    internal var dX: Int32 = -1
    internal var dY: Int32 = 0
    internal var dW: Int32 = 0
    internal var dH: Int32 = 0
    internal var typed: ArrayList<String> = ArrayList<String>()
    internal var preedit: ArrayList<String> = ArrayList<String>()
    /** 输入法内联预编辑开关（默认关闭，见 setImePreedit） */
    internal var preeditEnabled: Bool = false
    internal var caret: Int32 = 0
    internal var scrollLine: Int32 = 0
    /** 模态视图是否打开（MVP 用全窗口模态页模拟对话框） */
    internal var modalOpen: Bool = false
    /** 自定义视图（setView 注入）；为 None 时渲染内置演示页 */
    internal var customView: Option<() -> Element> = None
    internal var anchor: Int32 = 0
    /* 编辑历史（Ctrl+Z / Ctrl+Y）；快照在每次改动前压入，最多保留 100 步 */
    internal var undoStack: ArrayList<EditState> = ArrayList<EditState>()
    internal var redoStack: ArrayList<EditState> = ArrayList<EditState>()
    /* 光标闪烁：只在输入框获得焦点时切换，靠局部重绘而不是整帧 */
    internal var caretOn: Bool = true
    /* 双击选词：记录上次按下时间与位置（毫秒 + DIP 坐标） */
    internal var lastClickMs: Int64 = 0
    internal var lastClickX: Float32 = 0.0
    internal var lastClickY: Float32 = 0.0
    /* 多行编辑区（TextArea）：独立于输入框的缓冲、光标、选择、撤销栈与滚动行 */
    internal var taChars: ArrayList<String> = ArrayList<String>()
    internal var taCaret: Int32 = 0
    internal var taAnchor: Int32 = 0
    internal var taScroll: Int32 = 0
    internal var taRows: Int32 = 10
    /* 通用滚动容器的偏移（DIP）：MVP 一个窗口一个滚动容器，与输入框/多行区一致 */
    internal var scrollY: Int32 = 0
    /* 最近一次发布的无障碍节点（供 accessibilitySnapshot() 断言） */
    internal var lastA11y: ArrayList<CwA11yNode> = ArrayList<CwA11yNode>()
    internal var taUndo: ArrayList<EditState> = ArrayList<EditState>()
    internal var taRedo: ArrayList<EditState> = ArrayList<EditState>()

    /* 渲染线程与尺寸快照（C UI 线程写、渲染线程读，统一在 sizeLock 下） */
    internal let renderQ = LinkedBlockingQueue<RenderJob>(4)
    internal let sizeLock = Mutex()
    internal var renderW: Int32 = 0
    internal var renderH: Int32 = 0
    internal var renderScale: Float32 = 1.0
    internal let rendererDone = AtomicBool(false)
    internal var renderer: Option<Future<Unit>> = None
    internal var blinker: Option<Future<Unit>> = None

    internal var pressedX: Float32 = -1.0
    internal var pressedY: Float32 = -1.0
    internal var pressedIdx: Int32 = -1
    /* 滚动条拖动（v1.58）：kind 6/7/8/9 的右侧竖条可按住拖动，点轨道按比例跳转 */
    internal var barDragging: Bool = false
    internal var barKind: Int32 = 0
    internal var barGrab: Int32 = 0
    internal var focusIdx: Int32 = -1   /* 键盘焦点：Tab 在按钮间循环，Enter 触发 */

    /* 虚拟化列表（演示用数据）；只有 [listScroll, listScroll+listRows) 参与绘制 */
    internal var listItems: ArrayList<String> = ArrayList<String>()
    internal var listSel: Int32 = 0
    internal var listScroll: Int32 = 0
    internal var listRows: Int32 = 6
    internal var listEmptyText: String = "暂无数据"
    internal var tableEmptyText: String = "暂无数据"
    /* 表格（kind 9）与下拉框（kind 10）状态 */
    internal var tableHeaders: Array<String> = Array<String>()
    internal var tableData: Array<Array<String>> = Array<Array<String>>()
    internal var tableSel: Int32 = 0
    internal var tableScroll: Int32 = 0
    internal var tableVisible: Int32 = 6
    internal var selectOptions: Array<String> = Array<String>()
    internal var selectSel: Int32 = 0
    internal var selectOpen: Bool = false
    internal var selectOnSelect: Option<(Int32) -> Unit> = None
    internal var tableOnSelect: Option<(Int32) -> Unit> = None
    internal var selPopupX: Float32 = 0.0
    internal var selPopupY: Float32 = 0.0
    internal var selPopupW: Float32 = 0.0

    public init(spec: WindowSpec) {
        this.token = createApp(spec.title,
            Int32(spec.width + 0.5), Int32(spec.height + 0.5),
            resizable: spec.resizable)
        registerHandler(this.token, { e => dispatchEvent(this, e) })
        /* 平台层默认用 CW_IME_PREEDIT=1 决定是否内联预编辑，这里同步一次，
         * 免得「平台开了、界面层却把预编辑事件丢掉」 */
        let envPre = getVariable("CW_IME_PREEDIT")
        this.preeditEnabled = match (envPre) {
            case Some(v) => v == "1"
            case None => false
        }
        this.renderer = Some(spawn { startRenderLoop(this) })
        this.blinker = Some(spawn { startBlinkLoop(this) })
        // C 建窗时已投递过 resize，但那时 handler 尚未注册；主动投递一次 Redraw 补首帧
        postRedraw(this.token)
    }

}

/* 顶层转发：类体内不能调用 extend 中声明的成员，所以初始化路径统一经由这些函数 */
func dispatchEvent(a: App, e: CwEvent): Unit {
    a.onNativeEvent(e)
}

func startRenderLoop(a: App): Unit {
    a.renderLoop()
}

func startBlinkLoop(a: App): Unit {
    a.blinkLoop()
}
