package cangwu.ui

import cangwu.core.*
import cangwu.ffi.*
import std.collection.*
import std.collection.concurrent.*
import std.sync.*

extend App {
    func updateSliderDrag(x: Float32, y: Float32): Unit {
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


    func onSlide(v: Float64): Unit {
        this.ratio = v
        println("[slider] value=${v}")
    }


    func onCheckChange(v: Bool): Unit {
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


    func onCountClick(): Unit {
        this.counter++
        println("[counter] now ${this.counter}")
        this.requestRedrawRect(24.0, 80.0, 700.0, 40.0)
    }


    public func run(): Int64 {
        this.runLock.lock()
        try {
            if (this.ran) {
                println("[cangwu] this.run() called twice; second call ignored")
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

    public func setView(f: Option<() -> Element>): Unit {
        this.customView = f
        this.requestRedraw()
    }

    /* 设置列表数据（全量保存，只有可见行参与绘制）与可见行数 */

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

    func requestRender(): Unit {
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
