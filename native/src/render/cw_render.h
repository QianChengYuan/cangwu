/* native/src/render/cw_render.h —— 渲染后端内部接口（不属于对外 C ABI）
 *
 * 对外 ABI 只有 cw_frame_acquire/submit/release 三个函数（§4.4）；
 * 本文件定义它们的实现侧契约，让「CPU 光栅 / Skia / Metal」可以整体替换，
 * 而 cw_win32.c 与仓颉侧代码不感知具体后端。
 */
#ifndef CW_RENDER_H
#define CW_RENDER_H

#include <stdint.h>
#include "cw/abi.h"

typedef struct cw_render_backend {
    const char* name;      /* "cpu" / "skia" ...，用于日志与诊断 */

    /* init 在 app_create 时调用；hwnd 供 GPU 后端用，CPU 后端忽略；w/h 可先传 0 */
    int  (*init)(void* hwnd, int32_t w, int32_t h);
    void (*shutdown)(void);

    /* 帧槽协议：与 cw_frame_* ABI 一一对应 */
    cw_status (*acquire)(cw_frame_desc* out);
    cw_status (*submit)(uint32_t slot);
    /* 脏区提交：只呈现该矩形（帧内物理像素）；为 NULL 时回退整帧 submit */
    cw_status (*submit_rect)(uint32_t slot, int32_t dx, int32_t dy, int32_t dw, int32_t dh);
    cw_status (*release)(uint32_t slot);

    /* 尺寸变化：后端自行决定是否重建缓存（被占用时可延迟） */
    void (*resize)(int32_t w, int32_t h);

    /* UI 线程上屏：hwnd 是 Win32 窗口句柄；跨平台后端在各自文件里解释它 */
    void (*present)(void* hwnd);

    /* 文本绘制到已 acquire 的帧槽（光栅职责，属 C 层：字体/度量/抗锯齿，§5.3）；
     * (x,y) 是帧内物理像素左上角；px 为字号（物理像素）；color 为 0xRRGGBB。
     * 只允许 acquire 持有者在 submit 前调用；GDI 占位实现，Phase 1 换 HarfBuzz/Skia。 */
    cw_status (*text)(uint32_t slot, int32_t x, int32_t y, int32_t px, const char* utf8, uint32_t color);

    /* 实心矩形填充到已 acquire 的帧槽（BGRA8、不混色）；(x,y,w,h) 为帧内物理像素 */
    cw_status (*fill_rect)(uint32_t slot, int32_t x, int32_t y, int32_t w, int32_t h, uint32_t color);
} cw_render_backend;

/* 当前唯一后端：CPU 光栅（BGRA8 双缓冲 + StretchDIBits） */
extern const cw_render_backend cw_render_cpu;
extern const cw_render_backend cw_render_skia;  /* 运行时 LoadLibrary(cw_skia.dll)，缺失则 select 回退 */

/* 累计「因几何不符被丢弃」的帧数。平台层在 present 前后比较它，
 * 发现丢弃就补发一次 resize 事件，逼上层整帧重画（避免窗口停在旧画面）。 */
int cw_render_dropped_frames(void);

#endif /* CW_RENDER_H */

/* v1.57：cpu 后端的帧内裁剪入口（skia 后端忽略裁剪）。 */
void cw_render_cpu_clip(uint32_t slot, int32_t x, int32_t y, int32_t w, int32_t h);
