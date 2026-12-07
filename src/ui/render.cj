package cangwu.ui

import cangwu.core.*
import cangwu.ffi.*
import std.collection.*
import std.collection.concurrent.*
import std.sync.*

extend App {
    func view(): Element {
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

    func onResize(e: CwEvent): Unit {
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

    func renderLoop(): Unit {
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

    func renderOneFrame(w: Int32, h: Int32, s: Float32): Unit {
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

    func restoreDirtyFull(): Unit {
        this.sizeLock.lock()
        try {
            this.fullDirty = true
        } finally {
            this.sizeLock.unlock()
        }
        this.dirty.store(true)
        this.requestRender()
    }


    func enqueueRender(): Unit {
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


    func renderFrame(fb: FrameBuffer, w: Int32, h: Int32, s: Float32): Unit {
        if (w <= 0 || h <= 0) {
            return
        }
        var y: Int32 = 0
        let fh = Float64(h)
        while (y < h) {
            /* 主题渐变：bgTop → bgBottom 线性插值（默认值等于原先的 26..96 / 38..78 / 64） */
            fb.fillRect(0, y, w, 1, lerpColor(this.theme.bgTop, this.theme.bgBottom, Float64(y) / fh))
            y++
        }
        fb.fillRect(0, 0, w, 8, this.theme.topStrip)
        fb.fillRect(0, h - 8, w, 8, this.theme.bottomStrip)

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
                    fb.text(fx, fy, px, n.label, this.theme.text)
                case 1 =>
                    let bw = Int32(Float64(n.width) * Float64(s) + 0.5)
                    let bh = Int32(Float64(n.height) * Float64(s) + 0.5)
                    fb.fillRect(fx, fy, bw, bh, if (n.enabled) { this.theme.buttonBg } else { this.theme.disabledBg })
                    fb.fillRect(fx, fy, bw, 2, if (n.enabled) { this.theme.buttonTop } else { this.theme.disabledTop })
                    let tw = Int32(textWidth(n.label, 16.0) * Float64(s) + 0.5)
                    let th = Int32(textHeight(16.0) * Float64(s) + 0.5)
                    fb.text(fx + (bw - tw) / 2, fy + (bh - th) / 2, px, n.label,
                        if (n.enabled) { this.theme.buttonText } else { this.theme.disabledText })
                case 4 =>
                    let box = Int32(20.0 * Float64(s) + 0.5)
                    fb.fillRect(fx, fy, box, box, if (n.label.size >= 0) { this.theme.checkBg } else { this.theme.checkBg })
                    fb.fillRect(fx, fy, box, Int32(1.0 * Float64(s)), this.theme.checkBorder)
                    fb.fillRect(fx, fy + box - Int32(1.0 * Float64(s)), box, Int32(1.0 * Float64(s)), this.theme.checkBorder)
                    fb.fillRect(fx, fy, Int32(1.0 * Float64(s)), box, this.theme.checkBorder)
                    fb.fillRect(fx + box - Int32(1.0 * Float64(s)), fy, Int32(1.0 * Float64(s)), box, this.theme.checkBorder)
                    let checkedNow = this.checked
                    if (checkedNow) {
                        fb.fillRect(fx + Int32(5.0 * Float64(s)), fy + Int32(5.0 * Float64(s)),
                                    box - Int32(10.0 * Float64(s)), box - Int32(10.0 * Float64(s)), this.theme.subtle)
                    }
                    fb.text(fx + box + Int32(8.0 * Float64(s)), fy + Int32(1.0 * Float64(s)), px, n.label,
                        if (n.enabled) { this.theme.textStrong } else { this.theme.disabledText })
                case 3 =>
                    let bw3 = Int32(Float64(n.width) * Float64(s) + 0.5)
                    let bh3 = Int32(Float64(n.height) * Float64(s) + 0.5)
                    fb.fillRect(fx, fy, bw3, bh3, this.theme.fieldBg)
                    fb.fillRect(fx, fy, bw3, Int32(2.0 * Float64(s)), this.theme.border)
                    fb.fillRect(fx, fy + bh3 - Int32(2.0 * Float64(s)), bw3, Int32(2.0 * Float64(s)), this.theme.border)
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
                                    fb.fillRect(tx3 + Int32(w1 * Float64(s)), ly, Int32((w2 - w1) * Float64(s) + 0.5), Int32(lineH3 * Float64(s)), this.theme.highlight)
                                }
                                li++
                            }
                        }
                    }
                    var li2: Int32 = 0
                    for (ln in lines3) {
                        if (ln.text.size > 0 && li2 >= first3 && li2 < last3) {
                            let ly = ty3 + Int32((Float64(li2 - first3) * lineH3) * Float64(s))
                            /* 密码框：每个字符画成掩码点，宽度仍按原字符算，避免光标错位 */
                            if (n.password) {
                                var shown = ""
                                for (ch in ln.text) {
                                    shown = shown + "•"
                                }
                                fb.text(tx3, ly, px, shown, this.theme.textStrong)
                            } else {
                                fb.text(tx3, ly, px, ln.text, this.theme.textStrong)
                            }
                        }
                        li2++
                    }
                    /* 空内容时显示占位提示（不参与点击定位与光标） */
                    if (n.placeholder.size > 0 && this.typedText().size == 0 && this.preeditText().size == 0) {
                        fb.text(tx3, ty3, px, this.fitText(n.placeholder, 16.0, innerW3 * Float64(s)), this.theme.checkBorder)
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
                                fb.text(tx3 + Int32(baseW * Float64(s)), ly, px, shown, this.theme.muted)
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
                            fb.fillRect(tx3 + Int32(colW * Float64(s)), ly, Int32(2.0 * Float64(s)), Int32(lineH3 * Float64(s)), this.theme.textStrong)
                        }
                    }
                case 5 =>
                    let bw5 = Int32(Float64(n.width) * Float64(s) + 0.5)
                    let cy5 = fy + Int32(Float64(n.height) * 0.5 * Float64(s))
                    let trackH = Int32(4.0 * Float64(s))
                    fb.fillRect(fx, cy5 - trackH / 2, bw5, trackH, this.theme.border)
                    let filled = Int32(Float64(bw5) * this.ratio + 0.5)
                    fb.fillRect(fx, cy5 - trackH / 2, filled, trackH, this.theme.accent)
                    let knob = Int32(12.0 * Float64(s))
                    fb.fillRect(fx + filled - knob / 2, cy5 - knob / 2, knob, knob, this.theme.textStrong)
                    fb.text(fx + bw5 + Int32(8.0 * Float64(s)), cy5 - Int32(8.0 * Float64(s)), px, n.label, this.theme.textStrong)
                case 11 =>
                    /* 范围滑块：轨道 + 已填充段 + 旋钮 + 右侧标签；禁用时整体变灰 */
                    let bw11 = Int32(Float64(n.width) * Float64(s) + 0.5)
                    let cy11 = fy + Int32(Float64(n.height) * 0.5 * Float64(s))
                    let trackH11 = Int32(4.0 * Float64(s))
                    let span11 = n.maxValue - n.minValue
                    let ratio11: Float64 = if (span11 <= 0.0) { 0.0 } else { clamp01((n.value - n.minValue) / span11) }
                    let trackColor: UInt32 = if (n.enabled) { 0xFF3A4556 } else { 0xFF2A3648 }
                    let fillColor: UInt32 = if (n.enabled) { 0xFF5B8DB8 } else { 0xFF3C4A5E }
                    let knobColor: UInt32 = if (n.enabled) { 0xFFDCE6F2 } else { 0xFF7C8798 }
                    fb.fillRect(fx, cy11 - trackH11 / 2, bw11, trackH11, trackColor)
                    let filled11 = Int32(Float64(bw11) * ratio11 + 0.5)
                    fb.fillRect(fx, cy11 - trackH11 / 2, filled11, trackH11, fillColor)
                    let knob11 = Int32(12.0 * Float64(s))
                    fb.fillRect(fx + filled11 - knob11 / 2, cy11 - knob11 / 2, knob11, knob11, knobColor)
                    fb.text(fx + bw11 + Int32(8.0 * Float64(s)), cy11 - Int32(8.0 * Float64(s)), px, n.label, knobColor)
                case 6 =>
                    /* 虚拟化列表：只画 [first, first+rows) 这些行，其余行不参与绘制 */
                    let bw6 = Int32(Float64(n.width) * Float64(s) + 0.5)
                    let bh6 = Int32(Float64(n.height) * Float64(s) + 0.5)
                    let rowH6 = Int32(28.0 * Float64(s) + 0.5)
                    fb.fillRect(fx, fy, bw6, bh6, this.theme.listBg)
                    fb.fillRect(fx, fy, bw6, Int32(1.0 * Float64(s)), this.theme.border)
                    let first = this.listFirstRow(n)
                    let total = Int32(n.items.size)
                    /* 无数据：居中画占位文案 */
                    if (total == 0) {
                        let t = this.fitText(this.listEmptyText, 16.0, Float64(n.width) - 16.0)
                        let tw = Int32(textWidth(t, 16.0) * Float64(s) + 0.5)
                        let th = Int32(textHeight(16.0) * Float64(s) + 0.5)
                        fb.text(fx + (bw6 - tw) / 2, fy + (bh6 - th) / 2, px, t, this.theme.checkBorder)
                    }
                    var r: Int32 = 0
                    while (r < n.rows) {
                        let idx = first + r
                        if (idx >= total) { break }
                        let ry = fy + r * rowH6
                        if (idx == n.sel) {
                            fb.fillRect(fx + 1, ry, bw6 - 2, rowH6, this.theme.selection)
                        }
                        let textY = ry + (rowH6 - Int32(textHeight(16.0) * Float64(s) + 0.5)) / 2
                        fb.text(fx + Int32(8.0 * Float64(s)), textY, px, n.items[Int64(idx)], this.theme.textStrong)
                        r++
                    }
                    /* 滚动条：总项数 > 可见行数时才画指示条 */
                    if (total > n.rows) {
                        let trackW = Int32(4.0 * Float64(s))
                        let trackX = fx + bw6 - trackW - Int32(2.0 * Float64(s))
                        fb.fillRect(trackX, fy + 2, trackW, bh6 - 4, this.theme.trackBg)
                        let maxScroll: Int32 = if (total > n.rows) { total - n.rows } else { Int32(1) }
                        let thumbH = Int32(Float64(bh6 - 4) * Float64(n.rows) / Float64(total))
                        let thumbY = fy + 2 + Int32(Float64(bh6 - 4 - thumbH) * Float64(first) / Float64(maxScroll))
                        fb.fillRect(trackX, thumbY, trackW, thumbH, this.theme.accent)
                    }
                case 9 =>
                    /* 表格：表头固定，数据行只画可见区间 */
                    let bw9 = Int32(Float64(n.width) * Float64(s) + 0.5)
                    let bh9 = Int32(Float64(n.height) * Float64(s) + 0.5)
                    let rowH9 = Int32(26.0 * Float64(s) + 0.5)
                    let headH9 = rowH9
                    fb.fillRect(fx, fy, bw9, bh9, this.theme.listBg)
                    fb.fillRect(fx, fy, bw9, headH9, this.theme.checkBg)
                    let cols9 = Int32(n.headers.size)
                    let colW9: Int32 = if (cols9 > 0) { bw9 / Int32(cols9) } else { bw9 }
                    var c9: Int32 = 0
                    while (c9 < cols9) {
                        let cx9 = fx + c9 * colW9
                        let fit9 = this.fitText(n.headers[Int64(c9)], 16.0, Float64(colW9) / Float64(s) - 12.0)
                        fb.text(cx9 + Int32(8.0 * Float64(s)), fy + Int32(4.0 * Float64(s)), px, fit9, this.theme.subtle)
                        if (c9 > 0) {
                            fb.fillRect(cx9, fy, Int32(1.0 * Float64(s)), bh9, this.theme.trackBg)
                        }
                        c9++
                    }
                    fb.fillRect(fx, fy + headH9, bw9, Int32(1.0 * Float64(s)), this.theme.border)
                    let first9 = this.tableFirstRow(n)
                    let total9 = Int32(n.tableRows.size)
                    /* 无数据：表头下方居中画占位文案 */
                    if (total9 == 0) {
                        let t9 = this.fitText(this.tableEmptyText, 16.0, Float64(n.width) - 16.0)
                        let tw9 = Int32(textWidth(t9, 16.0) * Float64(s) + 0.5)
                        let th9 = Int32(textHeight(16.0) * Float64(s) + 0.5)
                        let bodyH9 = bh9 - headH9
                        fb.text(fx + (bw9 - tw9) / 2, fy + headH9 + (bodyH9 - th9) / 2, px, t9, this.theme.checkBorder)
                    }
                    var r9: Int32 = 0
                    while (r9 < n.rows) {
                        let idx9 = first9 + r9
                        if (idx9 >= total9) { break }
                        let ry9 = fy + headH9 + r9 * rowH9
                        if (idx9 == n.sel) {
                            fb.fillRect(fx + 1, ry9, bw9 - 2, rowH9, this.theme.selection)
                        } else if (r9 % 2 == 1) {
                            fb.fillRect(fx + 1, ry9, bw9 - 2, rowH9, this.theme.checkBg)
                        }
                        let rowVals9 = n.tableRows[Int64(idx9)]
                        var c9b: Int32 = 0
                        while (c9b < cols9) {
                            let cell9: String = if (Int64(c9b) < Int64(rowVals9.size)) { rowVals9[Int64(c9b)] } else { "" }
                            let fitCell = this.fitText(cell9, 16.0, Float64(colW9) / Float64(s) - 12.0)
                            let ty9 = ry9 + (rowH9 - Int32(textHeight(16.0) * Float64(s) + 0.5)) / 2
                            fb.text(fx + c9b * colW9 + Int32(8.0 * Float64(s)), ty9, px, fitCell, this.theme.textStrong)
                            c9b++
                        }
                        r9++
                    }
                    if (total9 > n.rows) {
                        let trkW9 = Int32(4.0 * Float64(s))
                        let trkX9 = fx + bw9 - trkW9 - Int32(2.0 * Float64(s))
                        let trkY9 = fy + headH9 + Int32(2.0 * Float64(s))
                        let trkH9 = bh9 - headH9 - Int32(4.0 * Float64(s))
                        fb.fillRect(trkX9, trkY9, trkW9, trkH9, this.theme.trackBg)
                        let maxS9: Int32 = if (total9 > n.rows) { total9 - n.rows } else { Int32(1) }
                        let thumbH9 = Int32(Float64(trkH9) * Float64(n.rows) / Float64(total9))
                        let thumbY9 = trkY9 + Int32(Float64(trkH9 - thumbH9) * Float64(first9) / Float64(maxS9))
                        fb.fillRect(trkX9, thumbY9, trkW9, thumbH9, this.theme.accent)
                    }
                case 10 =>
                    /* 下拉框：边框 + 当前值 + 展开箭头；候选列表在 drawSelectPopup 里叠加绘制 */
                    let bw10 = Int32(Float64(n.width) * Float64(s) + 0.5)
                    let bh10 = Int32(Float64(n.height) * Float64(s) + 0.5)
                    fb.fillRect(fx, fy, bw10, bh10, this.theme.fieldBg)
                    let border10 = if (this.selectOpen && this.focusIsSelect()) { this.theme.focusRing } else { this.theme.border }
                    let bt10 = Int32(1.5 * Float64(s))
                    let bw10b: Int32 = if (bt10 > 0) { bt10 } else { 1 }
                    fb.fillRect(fx, fy, bw10, bw10b, border10)
                    fb.fillRect(fx, fy + bh10 - bw10b, bw10, bw10b, border10)
                    fb.fillRect(fx, fy, bw10b, bh10, border10)
                    fb.fillRect(fx + bw10 - bw10b, fy, bw10b, bh10, border10)
                    let cur10: String = if (n.sel >= 0 && Int64(n.sel) < Int64(n.options.size)) { n.options[Int64(n.sel)] } else { "" }
                    let ty10 = fy + (bh10 - Int32(textHeight(16.0) * Float64(s) + 0.5)) / 2
                    let fit10 = this.fitText(cur10, 16.0, Float64(n.width) - 26.0)
                    fb.text(fx + Int32(8.0 * Float64(s)), ty10, px, fit10,
                        if (n.enabled) { this.theme.textStrong } else { this.theme.disabledText })
                    let ax10 = fx + bw10 - Int32(16.0 * Float64(s))
                    let ay10 = fy + bh10 / 2 - Int32(2.0 * Float64(s))
                    var k10: Int32 = 0
                    while (k10 < 4) {
                        let rowW = Int32(8.0 * Float64(s)) - k10 * Int32(2.0 * Float64(s))
                        fb.fillRect(ax10 + k10 * Int32(1.0 * Float64(s)), ay10 + k10 * Int32(2.0 * Float64(s)), rowW, Int32(2.0 * Float64(s)), this.theme.subtle)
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
                    fb.fillRect(fx, fy, bw7, bh7, this.theme.fieldBg)
                    fb.fillRect(fx, fy, bw7, Int32(2.0 * Float64(s)), this.theme.border)
                    fb.fillRect(fx, fy + bh7 - Int32(2.0 * Float64(s)), bw7, Int32(2.0 * Float64(s)), this.theme.border)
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
                                    fb.fillRect(tx7 + Int32(w1 * Float64(s)), ly7, Int32((w2 - w1) * Float64(s) + 0.5), Int32(lineH7 * Float64(s)), this.theme.highlight)
                                }
                                li++
                            }
                        }
                    }
                    if (lines7.size == 1 && lines7[0].text.size == 0 && n.label.size > 0) {
                        fb.text(tx7, ty7, px, n.label, this.theme.checkBorder)
                    }
                    var li7: Int32 = 0
                    for (ln in lines7) {
                        if (ln.text.size > 0 && li7 >= first7 && li7 < last7) {
                            let ly7 = ty7 + Int32((Float64(li7 - first7) * lineH7) * Float64(s))
                            fb.text(tx7, ly7, px, ln.text, this.theme.textStrong)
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
                            fb.fillRect(cx7, cy7, Int32(2.0 * Float64(s)), Int32(lineH7 * Float64(s)), this.theme.textStrong)
                        }
                    }
                    if (Int32(lines7.size) > rows7) {
                        let trkW = Int32(4.0 * Float64(s))
                        let trkX = fx + bw7 - trkW - Int32(2.0 * Float64(s))
                        fb.fillRect(trkX, fy + 2, trkW, bh7 - 4, this.theme.trackBg)
                        let thumbH = Int32(Float64(bh7 - 4) * Float64(rows7) / Float64(lines7.size))
                        let thumbY = fy + 2 + Int32(Float64(bh7 - 4 - thumbH) * Float64(first7) / Float64(maxS7))
                        fb.fillRect(trkX, thumbY, trkW, thumbH, this.theme.accent)
                    }
                case 8 =>
                    /* 滚动容器：背景 + 右侧滚动条；子节点各自按 clip 绘制 */
                    let bw8 = Int32(Float64(n.width) * Float64(s) + 0.5)
                    let bh8 = Int32(Float64(n.height) * Float64(s) + 0.5)
                    fb.fillRect(fx, fy, bw8, bh8, this.theme.panelBg)
                    let contentH: Int32 = if (n.sel > n.height) { n.sel } else { Int32(1) }
                    if (n.sel > n.height) {
                        let trkW = Int32(4.0 * Float64(s))
                        let trkX = fx + bw8 - trkW - Int32(2.0 * Float64(s))
                        fb.fillRect(trkX, fy + 2, trkW, bh8 - 4, this.theme.trackBg)
                        let maxOff: Int32 = if (contentH > n.height) { contentH - n.height } else { Int32(1) }
                        let thumbH = Int32(Float64(bh8 - 4) * Float64(n.height) / Float64(contentH))
                        let thumbY = fy + 2 + Int32(Float64(bh8 - 4 - thumbH) * Float64(this.scrollY) / Float64(maxOff))
                        fb.fillRect(trkX, thumbY, trkW, thumbH, this.theme.accent)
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
                            fb.fillRect(bx - 2, by - 2, bwid + 4, 2, this.theme.focusRing)
                            fb.fillRect(bx - 2, by + bhei, bwid + 4, 2, this.theme.focusRing)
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
}
