/*
 * 主题：把散落在绘制代码里的颜色字面量收敛为一组可替换字段。
 * 默认值与原先的硬编码颜色保持一致，因此不设置主题时画面不变。
 */
package cangwu.ui

public class Theme {
    /* 窗口背景竖直渐变的两端 */
    public var bgTop: UInt32 = 0xFF1A2640
    public var bgBottom: UInt32 = 0xFF604E40
    /* 顶部/底部装饰条 */
    public var topStrip: UInt32 = 0xFF4E9A8B
    public var bottomStrip: UInt32 = 0xFF2B4C6F
    /* 文字 */
    public var text: UInt32 = 0xFFE8EEF7
    public var textStrong: UInt32 = 0xFFDCE6F2
    public var muted: UInt32 = 0xFF93A6BE
    public var subtle: UInt32 = 0xFF9FB3C8
    /* 强调色与按钮 */
    public var accent: UInt32 = 0xFF5B8DB8
    public var buttonBg: UInt32 = 0xFF3B6EA5
    public var buttonTop: UInt32 = 0xFF7FB3E8
    public var buttonText: UInt32 = 0xFFF2F5F9
    /* 容器与面板 */
    public var panelBg: UInt32 = 0xFF121722
    public var listBg: UInt32 = 0xFF161C28
    public var popupBg: UInt32 = 0xFF10151F
    public var trackBg: UInt32 = 0xFF232A38
    public var border: UInt32 = 0xFF3A4556
    /* 输入框、复选框 */
    public var fieldBg: UInt32 = 0xFF151A24
    public var checkBg: UInt32 = 0xFF1B2230
    public var checkBorder: UInt32 = 0xFF6B7A92
    /* 选中/焦点/禁用 */
    public var selection: UInt32 = 0xFF2B5A8C
    public var highlight: UInt32 = 0xFF4A90D9
    public var focusRing: UInt32 = 0xFFFFD166
    public var disabledBg: UInt32 = 0xFF2A3648
    public var disabledTop: UInt32 = 0xFF3C4A5E
    public var disabledText: UInt32 = 0xFF7C8798
    public var knob: UInt32 = 0xFFDCE6F2

    public init() {}

    /* 深拷贝：需要「改一份再 set」时用，避免直接改到当前在用实例 */
    public func copy(): Theme {
        let t = Theme()
        t.bgTop = this.bgTop
        t.bgBottom = this.bgBottom
        t.topStrip = this.topStrip
        t.bottomStrip = this.bottomStrip
        t.text = this.text
        t.textStrong = this.textStrong
        t.muted = this.muted
        t.subtle = this.subtle
        t.accent = this.accent
        t.buttonBg = this.buttonBg
        t.buttonTop = this.buttonTop
        t.buttonText = this.buttonText
        t.panelBg = this.panelBg
        t.listBg = this.listBg
        t.popupBg = this.popupBg
        t.trackBg = this.trackBg
        t.border = this.border
        t.fieldBg = this.fieldBg
        t.checkBg = this.checkBg
        t.checkBorder = this.checkBorder
        t.selection = this.selection
        t.highlight = this.highlight
        t.focusRing = this.focusRing
        t.disabledBg = this.disabledBg
        t.disabledTop = this.disabledTop
        t.disabledText = this.disabledText
        t.knob = this.knob
        return t
    }
}

/* 取渐变：t 先夹到 [0,1]（越界调用按端点处理，避免通道值回绕），再按通道线性插值 */
public func lerpColor(a: UInt32, b: UInt32, t: Float64): UInt32 {
    let tt: Float64 = if (t < 0.0) { 0.0 } else if (t > 1.0) { 1.0 } else { t }
    let ar = Int64((a >> 16) & 0xFF)
    let ag = Int64((a >> 8) & 0xFF)
    let ab = Int64(a & 0xFF)
    let br = Int64((b >> 16) & 0xFF)
    let bg = Int64((b >> 8) & 0xFF)
    let bb = Int64(b & 0xFF)
    let r = ar + Int64((Float64(br - ar) * tt) + 0.5)
    let g = ag + Int64((Float64(bg - ag) * tt) + 0.5)
    let bl = ab + Int64((Float64(bb - ab) * tt) + 0.5)
    return UInt32(0xFF000000) | (UInt32(r) << 16) | (UInt32(g) << 8) | UInt32(bl)
}
