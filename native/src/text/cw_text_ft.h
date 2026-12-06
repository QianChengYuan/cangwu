/* native/src/text/cw_text_ft.h —— Linux 文本光栅/度量（FreeType 实现）
 *
 * 设计文档 §5.3：Linux 下字体来自 Fontconfig/FreeType，字体/度量/抗锯齿属 C 层。
 * MVP 不做 Fontconfig 查询与字体族枚举，改为「候选路径 + 首字覆盖探测」：
 *   1) 环境变量 CW_FONT 指定的字体文件优先；
 *   2) 常见中文字体路径（文泉驿微米黑/正黑、Noto CJK、HarmonyOS Sans）；
 *   3) 以上都不存在时递归扫描 /usr/share/fonts 与 ~/.fonts 取第一个可加载字体。
 *
 * 文本模块被两个调用方共用：
 *   - cw_measure_text（仓颉布局线程，只读度量）；
 *   - CPU 光栅后端的 cw_frame_text（渲染线程，写像素）。
 * FreeType 的 face 不是线程安全的，因此所有 FT 调用都在模块内的一把互斥锁下进行。
 */
#ifndef CW_TEXT_FT_H
#define CW_TEXT_FT_H

#include <stdint.h>

/* 初始化 FreeType 与字体链；0 = 成功，负数 = 失败。重复调用幂等。 */
int cw_text_init(void);
void cw_text_shutdown(void);
int cw_text_ready(void);

/* 返回 utf8 在 px 像素字号下的物理像素宽度；px<=0 / 空串 / 未初始化返回 0。 */
int32_t cw_text_measure(int32_t px, const char* utf8);

/* 把 utf8 画到 BGRA8 缓冲区（stride 字节/行，w/h 为缓冲尺寸，帧内物理像素）。
 * (x, y_top) 为文本行左上角；rgb 为 0xRRGGBB；返回绘制总宽度（物理像素）。 */
int32_t cw_text_draw(uint8_t* pixels, int32_t stride, int32_t w, int32_t h,
                     int32_t px, int32_t x, int32_t y_top,
                     const char* utf8, uint32_t rgb);

/* v1.57：带裁剪框的绘制（帧内物理像素，cx0/cy0 含、cx1/cy1 不含）。
 * 传 cx0 < 0 表示不裁剪，等价于 cw_text_draw。滚动容器的边界行靠它裁掉越界部分。 */
int32_t cw_text_draw_clip(uint8_t* pixels, int32_t stride, int32_t w, int32_t h,
                          int32_t px, int32_t x, int32_t y_top,
                          const char* utf8, uint32_t rgb,
                          int32_t cx0, int32_t cy0, int32_t cx1, int32_t cy1);

/* 当前主字体的上沿/行高（物理像素），供占位画面垂直居中。 */
int32_t cw_text_ascent(int32_t px);
int32_t cw_text_line_height(int32_t px);

/* UTF-8 → 码点；返回消耗字节数（0 表示非法字节，需要调用方跳过 1 字节）。
 * 非法序列不抛错，直接产出 U+FFFD 语义由调用方决定。 */
static inline int cw_utf8_decode(const char* s, uint32_t* out_cp)
{
    const unsigned char* p = (const unsigned char*)s;
    if (!p || !p[0]) return 0;
    if (p[0] < 0x80) { *out_cp = p[0]; return 1; }
    if ((p[0] & 0xE0) == 0xC0 && (p[1] & 0xC0) == 0x80) {
        *out_cp = ((uint32_t)(p[0] & 0x1F) << 6) | (uint32_t)(p[1] & 0x3F);
        return 2;
    }
    if ((p[0] & 0xF0) == 0xE0 && (p[1] & 0xC0) == 0x80 && (p[2] & 0xC0) == 0x80) {
        *out_cp = ((uint32_t)(p[0] & 0x0F) << 12) | ((uint32_t)(p[1] & 0x3F) << 6)
                | (uint32_t)(p[2] & 0x3F);
        return 3;
    }
    if ((p[0] & 0xF8) == 0xF0 && (p[1] & 0xC0) == 0x80 && (p[2] & 0xC0) == 0x80
        && (p[3] & 0xC0) == 0x80) {
        *out_cp = ((uint32_t)(p[0] & 0x07) << 18) | ((uint32_t)(p[1] & 0x3F) << 12)
                | ((uint32_t)(p[2] & 0x3F) << 6) | (uint32_t)(p[3] & 0x3F);
        return 4;
    }
    *out_cp = 0xFFFD;
    return 1;
}

#endif /* CW_TEXT_FT_H */
