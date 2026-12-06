package cangwu.ui

import cangwu.ffi.*
import std.sync.*

extend App {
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
}
