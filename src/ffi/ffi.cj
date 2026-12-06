package cangwu.ffi

import std.sync.*
import std.collection.*

/*
 * cangwu.ffi —— 全部 FFI 声明与 unsafe 收敛点（设计文档 §2.1、§5.8）
 *
 * 本包规则：
 *   - foreign 声明、@C struct 镜像、@C 回调跳板都只在本包出现；
 *   - unsafe 只在本包内出现，对外暴露的函数签名一律安全；
 *   - C 侧不保存仓颉传入的指针，回调只在 C UI 线程触发。
 */

/* ---- @C struct 镜像（字段顺序/宽度与 native/include/cw/abi.h 一一对应） ---- */

@C
public struct CwEvent {
    public var size: UInt32 = 0
    public var kind: UInt32 = 0
    public var tsNs: UInt64 = 0
    public var window: UInt64 = 0
    public var a: Int32 = 0
    public var b: Int32 = 0
    public var c: Int32 = 0
    public var d: Int32 = 0
    public var fx: Float32 = 0.0
    public var fy: Float32 = 0.0
    public var flags: UInt32 = 0
    public var reserved: UInt32 = 0
}

@C
public struct CwWindowDesc {
    public var size: UInt32 = 0
    public var abiVersion: UInt32 = 0
    var titleUtf8: CPointer<UInt8> = CPointer<UInt8>()
    public var width: Int32 = 0
    public var height: Int32 = 0
    public var resizable: UInt32 = 1
    public var reserved: UInt32 = 0
}

@C
public struct CwFrameDesc {
    public var size: UInt32 = 0
    public var abiVersion: UInt32 = 0
    public var slot: UInt32 = 0
    public var width: Int32 = 0
    public var height: Int32 = 0
    public var stride: UInt32 = 0
    public var format: UInt32 = 0
    public var pixels: CPointer<Unit> = CPointer<Unit>()
    public var reserved: UInt32 = 0
}

/* ---- foreign 声明（无命名参数、无默认值，见 F13） ---- */

foreign func cw_abi_version(): UInt32
foreign func cw_app_create(d: CPointer<CwWindowDesc>,
                           cb: CFunc<(UInt64, CPointer<CwEvent>) -> Unit>,
                           outApp: CPointer<UInt64>): Int32
foreign func cw_app_run(app: UInt64, outExit: CPointer<Int32>): Int32
foreign func cw_app_post(app: UInt64, ev: CPointer<CwEvent>): Int32
foreign func cw_app_post_cmd(app: UInt64, cmd: UInt32, arg: Int64): Int32
foreign func cw_app_destroy(app: UInt64): Unit
foreign func cw_display_scale(app: UInt64, outScale: CPointer<Float32>): Int32
foreign func cw_frame_acquire(app: UInt64, out: CPointer<CwFrameDesc>): Int32
foreign func cw_frame_submit(app: UInt64, slot: UInt32): Int32
foreign func cw_frame_submit_rect(app: UInt64, slot: UInt32, dx: Int32, dy: Int32, dw: Int32, dh: Int32): Int32
foreign func cw_frame_release(app: UInt64, slot: UInt32): Int32
foreign func cw_measure_text(utf8: CPointer<UInt8>, px: Int32): Int32

foreign func cw_frame_text(app: UInt64, slot: UInt32, x: Int32, y: Int32, px: Int32,
                           utf8: CPointer<UInt8>, color: UInt32): Int32
foreign func cw_frame_clip(app: UInt64, slot: UInt32, x: Int32, y: Int32, w: Int32, h: Int32): Int32

foreign func cw_frame_fill_rect(app: UInt64, slot: UInt32, x: Int32, y: Int32, w: Int32, h: Int32,
                                color: UInt32): Int32
foreign func cw_clipboard_get(buf: CPointer<UInt8>, cap: UIntNative, outLen: CPointer<UIntNative>): Int32
foreign func cw_clipboard_set(utf8: CPointer<UInt8>, len: UIntNative): Int32
foreign func cw_last_error(buf: CPointer<UInt8>, cap: UIntNative): Int32

/* ---- 事件处理登记表（token -> handler），trampoline 与 App 之间唯一共享状态 ---- */

private let gLock = Mutex()
private var gHandlers = HashMap<UInt64, (CwEvent) -> Unit>()

public func registerHandler(app: UInt64, f: (CwEvent) -> Unit): Unit {
    gLock.lock()
    try {
        gHandlers[app] = f
    } finally {
        gLock.unlock()
    }
}

public func unregisterHandler(app: UInt64): Unit {
    gLock.lock()
    try {
        gHandlers.remove(app)
    } finally {
        gLock.unlock()
    }
}

func dispatchEvent(app: UInt64, e: CwEvent): Unit {
    var found: ?(CwEvent) -> Unit = None
    gLock.lock()
    try {
        found = gHandlers.get(app)
    } finally {
        gLock.unlock()
    }
    match (found) {
        case Some(f) =>
            try {
                f(e)
            } catch (err: Exception) {
                println("[cangwu] handler failed: ${err.message}")
            }
        case None => ()
    }
}

/* ---- C → 仓颉 的固定入口（不可捕获、不可泛型、不可有默认参数） ---- */

@C
func cwEventTrampoline(app: UInt64, ev: CPointer<CwEvent>): Unit {
    if (ev.isNull()) {
        return
    }
    let e = unsafe { ev.read() }      // 值拷贝，指针随后失效
    dispatchEvent(app, e)             // 不阻塞 C UI 线程（MVP：仅查表分发）
}

/* ---- 安全封装：上层只看到这些签名 ---- */

/* C 侧错误串是 ASCII（见 cw_win32.c set_error 的全部调用点） */
func lastErrorString(): String {
    let cap: UIntNative = 256
    let buf = unsafe { LibC.malloc<UInt8>(count: Int64(cap)) }
    if (buf.isNull()) {
        return "<oom>"
    }
    unsafe { cw_last_error(buf, cap) }
    var n: Int64 = 0
    while (n < Int64(cap) - 1) {
        let b = unsafe { buf.read(n) }
        if (b == 0) {
            break
        }
        n++
    }
    let bytes = ArrayList<UInt8>()
    var i: Int64 = 0
    while (i < n) {
        bytes.add(unsafe { buf.read(i) })
        i++
    }
    let sb = StringBuilder()
    sb.append(String.fromUtf8(bytes.toArray()))
    unsafe { LibC.free(buf) }
    return sb.toString()
}

func statusOrThrow(st: Int32): Unit {
    if (st != 0) {
        throw Exception("cangwu ffi error ${st}: ${lastErrorString()}")
    }
}

public func abiVersion(): Int32 {
    return Int32(unsafe { cw_abi_version() })
}

public func createApp(title: String, width: Int32, height: Int32, resizable!: Bool = true): UInt64 {
    var desc = CwWindowDesc()
    desc.size = UInt32(sizeOf<CwWindowDesc>())
    desc.abiVersion = UInt32(abiVersion())
    desc.width = width
    desc.height = height
    desc.resizable = if (resizable) { 1 } else { 0 }

    let cs = unsafe { LibC.mallocCString(title) }
    desc.titleUtf8 = cs.getChars()

    var token: UInt64 = 0
    let st = unsafe { cw_app_create(inout desc, cwEventTrampoline, inout token) }
    unsafe { LibC.free(cs) }
    statusOrThrow(st)
    return token
}

public func runApp(app: UInt64): Int32 {
    var code: Int32 = 0
    let st = unsafe { cw_app_run(app, inout code) }
    statusOrThrow(st)
    return code
}

public func postClose(app: UInt64): Unit {
    statusOrThrow(unsafe { cw_app_post_cmd(app, 3, 0) })
}

/* 输入法内联预编辑开关：1 = 开启（平台层用预编辑事件上报），0 = 关闭（默认）。
 * 关闭时中文等组合输入仍可正常上屏，只是候选窗由输入法自己绘制。 */
public func postImePreedit(app: UInt64, enabled: Bool): Unit {
    statusOrThrow(unsafe { cw_app_post_cmd(app, 6, if (enabled) { 1 } else { 0 }) })
}

/* 请求重绘：投递 CW_EV_REDRAW 事件到 C UI 线程（C 广播后由 App 处理并 paint） */
public func postRedraw(app: UInt64): Unit {
    var ev = CwEvent()
    ev.size = UInt32(sizeOf<CwEvent>())
    ev.kind = 24
    ev.window = app
    statusOrThrow(unsafe { cw_app_post(app, inout ev) })
}

public func destroyApp(app: UInt64): Unit {
    unregisterHandler(app)
    unsafe { cw_app_destroy(app) }
}

/* 精确文本度量（物理像素）。失败返回 -1，调用方退回估算。 */
public func measureTextC(text: String, px: Int32): Int32 {
    if (px <= 0 || text.isEmpty()) { return 0 }
    let cs = unsafe { LibC.mallocCString(text) }
    let w = unsafe { cw_measure_text(cs.getChars(), px) }
    unsafe { LibC.free(cs) }
    return w
}

/* 读取系统剪贴板（UTF-8）。空剪贴板或平台不可用时返回 ""。 */
public func clipboardText(): String {
    var need: UIntNative = 0
    let st0 = unsafe { cw_clipboard_get(CPointer<UInt8>(), 0, inout need) }
    if (st0 != 0 || need == 0) {
        return ""
    }
    let cap = need + 1
    let buf = unsafe { LibC.malloc<UInt8>(count: Int64(cap)) }
    if (buf.isNull()) {
        return ""
    }
    var got: UIntNative = 0
    let rc = unsafe { cw_clipboard_get(buf, cap, inout got) }
    if (rc != 0 || got == 0) {
        unsafe { LibC.free(buf) }
        return ""
    }
    let bytes = ArrayList<UInt8>()
    var i: Int64 = 0
    while (i < Int64(got)) {
        bytes.add(unsafe { buf.read(i) })
        i++
    }
    unsafe { LibC.free(buf) }
    return String.fromUtf8(bytes.toArray())
}

/* 写入系统剪贴板（UTF-8）。X11 侧异步生效（下一轮事件分发），Win32 立即生效。 */
public func setClipboardText(text: String): Int32 {
    let cs = unsafe { LibC.mallocCString(text) }
    let st = unsafe { cw_clipboard_set(cs.getChars(), 0) }
    unsafe { LibC.free(cs) }
    return st
}

public func displayScale(app: UInt64): Float32 {    var s: Float32 = 1.0
    statusOrThrow(unsafe { cw_display_scale(app, inout s) })
    return s
}

/*
 * 帧缓冲：C 拥有像素内存，本类只借用指针写 BGRA8 像素（§4.4 帧槽协议）。
 * 上层（ui）不接触 CPointer：所有 unsafe 都在本包内。
 */
public class FrameBuffer {
    private let app: UInt64
    private let slot: UInt32
    public let width: Int32
    public let height: Int32
    private let stridePixels: Int64
    private let pixels: CPointer<UInt32>
    private var done: Bool = false

    init(app: UInt64, slot: UInt32, width: Int32, height: Int32,
         stride: UInt32, pixels: CPointer<UInt32>) {
        this.app = app
        this.slot = slot
        this.width = width
        this.height = height
        this.stridePixels = Int64(stride / 4)
        this.pixels = pixels
    }

    /* 颜色是 0xAARRGGBB；填充走 C 后端原语（CPU 直写像素 / Skia 画布），内存序 BGRA8 */
    /* v1.57：帧内裁剪。滚动容器的子节点绘制前设置，画完用 clearClip() 清除。 */
    public func clip(x: Int32, y: Int32, w: Int32, h: Int32): Unit {
        unsafe { cw_frame_clip(this.app, this.slot, x, y, w, h) }
    }

    public func clearClip(): Unit {
        this.clip(-1, -1, 0, 0)
    }

    public func fillRect(x: Int32, y: Int32, w: Int32, h: Int32, color: UInt32): Unit {
        if (this.done) {
            return
        }
        let st = unsafe { cw_frame_fill_rect(this.app, this.slot, x, y, w, h, color) }
        if (st != 0) {
            println("[cangwu] fill_rect st=${st}")
        }
    }

    /* 文本光栅交给 C 后端（字体/度量/抗锯齿属平台职责 §5.3）；(x,y) 帧内物理像素，px 字号 */
    public func text(x: Int32, y: Int32, px: Int32, s: String, color: UInt32): Unit {
        if (this.done) {
            return
        }
        let cs = unsafe { LibC.mallocCString(s) }
        let st = unsafe { cw_frame_text(this.app, this.slot, x, y, px, cs.getChars(), color) }
        unsafe { LibC.free(cs) }
        statusOrThrow(st)
    }

    /* 提交后 C UI 线程 present；失败时先尝试归还槽，再抛错（修「先置 done 后判错导致槽泄漏」） */
    /* 脏区提交：仅当 dx,dy,dw,dh 小于整帧时由后端裁剪呈现 */
    public func submitRect(dx: Int32, dy: Int32, dw: Int32, dh: Int32): Unit {
        if (this.done) { return }
        let st = unsafe { cw_frame_submit_rect(this.app, this.slot, dx, dy, dw, dh) }
        this.done = true
        if (st != 0) {
            unsafe { cw_frame_release(this.app, this.slot) }
            statusOrThrow(st)
        }
    }

    public func submit(): Unit {        if (this.done) {
            return
        }
        let st = unsafe { cw_frame_submit(this.app, this.slot) }
        if (st != 0) {
            this.done = true
            unsafe { cw_frame_release(this.app, this.slot) }
            statusOrThrow(st)
        }
        this.done = true
    }

    /* 放弃本次写入，把槽立即还回（幂等） */
    public func release(): Unit {
        if (this.done) {
            return
        }
        this.done = true
        unsafe { cw_frame_release(this.app, this.slot) }
    }
}

/* 取帧槽：两个槽都忙时返回 None（调用方下一事件再试，不阻塞）；描述符非法则归还并返回 None */
public func acquireFrame(app: UInt64): Option<FrameBuffer> {
    var d = CwFrameDesc()
    d.size = UInt32(sizeOf<CwFrameDesc>())
    if (unsafe { cw_frame_acquire(app, inout d) } != 0) {
        return None
    }
    let bad = d.width <= 0 || d.height <= 0 || d.stride < UInt32(Int64(d.width) * 4) ||
        d.format != 0
    if (bad) {
        unsafe { cw_frame_release(app, d.slot) }
        println("[cangwu] invalid frame descriptor: ${d.width}x${d.height} stride=${d.stride} fmt=${d.format}")
        return None
    }
    let px = unsafe { CPointer<UInt32>(d.pixels) }
    return Some(FrameBuffer(app, d.slot, d.width, d.height, d.stride, px))
}





/* 诊断用：注入一条 IME 预编辑事件，验证仓颉侧 kind=22 处理链路（不依赖真实输入法） */
public func postImePreedit(app: UInt64, codepoint: UInt32): Int32 {
    unsafe {
        var ev = CwEvent()
        ev.size = UInt32(sizeOf<CwEvent>())
        ev.kind = 22
        ev.a = Int32(codepoint)
        cw_app_post(app, inout ev)
    }
}

/* 诊断用：destroy 之后再投递事件，应得到 CW_ERR_CLOSED(-1) */
public func postAfterCloseProbe(app: UInt64): Int32 {
    unsafe { cw_app_post_cmd(app, 0, 0) }
}
/* ---- 无障碍发布 ----
 * 只发布"语义快照"（kind/矩形/名称），名称由 C 侧拷贝；动作模式不在此处暴露。 */
public class CwA11yNode {
    public let kind: Int32
    public let x: Int32
    public let y: Int32
    public let width: Int32
    public let height: Int32
    public let name: String
    public let state: Int32
    /* 控件的当前值（输入框文本 / 滑块百分比 / 列表摘要）；名称与值分开暴露给无障碍 */
    public let value: String

    public init(kind: Int32, x: Int32, y: Int32, width: Int32, height: Int32, name: String, state: Int32) {
        this(kind, x, y, width, height, name, "", state)
    }

    public init(kind: Int32, x: Int32, y: Int32, width: Int32, height: Int32, name: String,
                value: String, state: Int32) {
        this.kind = kind
        this.x = x
        this.y = y
        this.width = width
        this.height = height
        this.name = name
        this.value = value
        this.state = state
    }
}

foreign func cw_uia_publish_begin(): Unit
foreign func cw_uia_publish_node(kind: Int32, x: Int32, y: Int32, width: Int32, height: Int32,
                                 name: CPointer<UInt8>, state: Int32): Unit
foreign func cw_uia_publish_node2(kind: Int32, x: Int32, y: Int32, width: Int32, height: Int32,
                                  name: CPointer<UInt8>, value: CPointer<UInt8>, state: Int32): Unit
foreign func cw_uia_publish_end(): Unit

public func publishA11y(nodes: ArrayList<CwA11yNode>): Unit {
    unsafe { cw_uia_publish_begin() }
    for (n in nodes) {
        let cs = unsafe { LibC.mallocCString(n.name) }
        let vs = unsafe { LibC.mallocCString(n.value) }
        unsafe { cw_uia_publish_node2(n.kind, n.x, n.y, n.width, n.height, cs.getChars(), vs.getChars(), n.state) }
        unsafe {
            LibC.free(cs)
            LibC.free(vs)
        }
    }
    unsafe { cw_uia_publish_end() }
}



