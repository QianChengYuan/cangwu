/* native/src/render/cw_render_cpu.c — CPU 光栅后端（MVP 默认，§3.2）
 *
 * 职责：双缓冲帧槽的分配/提交/呈现。像素由本层 malloc/free 持有，
 *       生命周期与 cw_render_backend vtable 绑定，不暴露给仓颉（只借指针）。
 *
 * 修复点（评审问题）：
 *   - acquire/submit/release/present 都做 inited 与 slot 状态校验；
 *   - release 拒绝释放非 acquired 的槽（唯一写入方是 acquire 的持有者）；
 *   - resize 忙时不丢尺寸，记 pending_w/h，槽空闲后补做；
 *   - present 前按客户区裁剪，窗口缩小不会把旧尺寸画面贴到新客户区之外；
 *   - shutdown 发现槽仍被借用时拒绝释放内存。
 */
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <windows.h>

#include "cw/abi.h"
#include "cw_render.h"

typedef struct cpu_slot {
    unsigned char* pixels;      /* BGRA8（CreateDIBSection 的位图缓冲） */
    HBITMAP hbm;                /* DIB section 句柄，供 GDI 文本绘制 */
    int32_t w, h;
    uint32_t stride;            /* w * 4 */
    int state;                  /* 0 free / 1 acquired / 2 pending-present */
    /* 脏区必须属于提交它的那一槽：两槽先后提交时若共用一份全局脏区，
     * 先提交的帧会按后一帧的脏区贴图，屏幕上出现错位色带（v1.43 修复）。 */
    int has_dirty;
    int32_t dirty_x, dirty_y, dirty_w, dirty_h;
    /* 帧内裁剪（v1.57）：滚动容器的子节点必须裁到视口内，否则会画到容器外 */
    int clip_on;
    int32_t clip_x, clip_y, clip_w, clip_h;
} cpu_slot;

static struct {
    CRITICAL_SECTION cs;
    int inited;
    int32_t w, h;
    int32_t pending_w, pending_h;
    cpu_slot slots[2];
    BITMAPINFO bmi;
} g_cpu;

/* 因几何不符被丢弃的帧数：平台层据此请求一次重绘，避免窗口停在旧画面（v1.44）。 */
static int g_dropped_frames;

int cw_render_dropped_frames(void)
{
    return g_dropped_frames;
}

static void cpu_fill_bmi_locked(void)
{
    memset(&g_cpu.bmi, 0, sizeof(g_cpu.bmi));
    g_cpu.bmi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    g_cpu.bmi.bmiHeader.biWidth = g_cpu.w;
    g_cpu.bmi.bmiHeader.biHeight = -g_cpu.h;   /* top-down */
    g_cpu.bmi.bmiHeader.biPlanes = 1;
    g_cpu.bmi.bmiHeader.biBitCount = 32;
    g_cpu.bmi.bmiHeader.biCompression = BI_RGB;
}

static void cpu_free_slot_locked(cpu_slot* s)
{
    if (s->hbm) DeleteObject(s->hbm);
    s->pixels = NULL;
    s->hbm = NULL;
    s->w = s->h = 0;
    s->stride = 0;
    s->state = 0;
    s->has_dirty = 0;
}

/* 把空闲槽改成 g_cpu.w/h 的尺寸（调用方已填好 g_cpu.bmi）。失败返回 0。 */
static int cpu_resize_slot_locked(cpu_slot* s)
{
    cpu_free_slot_locked(s);
    s->w = g_cpu.w;
    s->h = g_cpu.h;
    s->stride = (uint32_t)g_cpu.w * 4u;
    s->hbm = CreateDIBSection(NULL, &g_cpu.bmi, DIB_RGB_COLORS,
                              (void**)&s->pixels, NULL, 0);
    if (!s->hbm || !s->pixels) {
        cpu_free_slot_locked(s);
        return 0;
    }
    s->state = 0;
    s->has_dirty = 0;
    return 1;
}

static int cpu_ensure_locked(int32_t w, int32_t h)
{
    if (w <= 0 || h <= 0) return CW_ERR_INVALID;
    if (w == g_cpu.w && h == g_cpu.h && g_cpu.slots[0].pixels) return CW_OK;
    for (int i = 0; i < 2; ++i) {
        if (g_cpu.slots[i].state != 0) return CW_ERR_BUSY;  /* 有帧在用，交给 pending */
        cpu_free_slot_locked(&g_cpu.slots[i]);
    }
    g_cpu.w = w;                 /* 先更新尺寸：cpu_fill_bmi_locked 读 g_cpu.w/h */
    g_cpu.h = h;
    for (int i = 0; i < 2; ++i) {
        cpu_slot* s = &g_cpu.slots[i];
        s->w = w; s->h = h;
        s->stride = (uint32_t)w * 4u;
        cpu_fill_bmi_locked();
        s->hbm = CreateDIBSection(NULL, &g_cpu.bmi, DIB_RGB_COLORS,
                                  (void**)&s->pixels, NULL, 0);
        if (!s->hbm || !s->pixels) {
            for (int j = 0; j < 2; ++j) cpu_free_slot_locked(&g_cpu.slots[j]);
            g_cpu.w = g_cpu.h = 0;
            return CW_ERR_NOMEM;
        }
        s->state = 0;
    }
    g_cpu.pending_w = g_cpu.pending_h = 0;
    cpu_fill_bmi_locked();
    return CW_OK;
}

static void cpu_apply_pending_locked(void)
{
    if (g_cpu.pending_w <= 0 || g_cpu.pending_h <= 0) return;
    if (g_cpu.slots[0].state != 0 || g_cpu.slots[1].state != 0) return;
    int32_t w = g_cpu.pending_w, h = g_cpu.pending_h;
    g_cpu.pending_w = g_cpu.pending_h = 0;
    if (cpu_ensure_locked(w, h) != CW_OK) {
        g_cpu.pending_w = w; g_cpu.pending_h = h;   /* 内存不足，留待下次 */
    }
}

static int cpu_init(void* hwnd, int32_t w, int32_t h)
{
    (void)hwnd;
    if (g_cpu.inited) return CW_OK;
    InitializeCriticalSection(&g_cpu.cs);
    g_cpu.inited = 1;
    EnterCriticalSection(&g_cpu.cs);
    int st = cpu_ensure_locked(w, h);
    LeaveCriticalSection(&g_cpu.cs);
    return st;
}

static void cpu_shutdown(void)
{
    if (!g_cpu.inited) return;
    EnterCriticalSection(&g_cpu.cs);
    if (g_cpu.slots[0].state != 0 || g_cpu.slots[1].state != 0) {
        LeaveCriticalSection(&g_cpu.cs);
        return;   /* 槽仍被借用：让调用方稍后重试，绝不 free 正在写的内存 */
    }
    cpu_free_slot_locked(&g_cpu.slots[0]);
    cpu_free_slot_locked(&g_cpu.slots[1]);
    g_cpu.w = g_cpu.h = 0;
    g_cpu.pending_w = g_cpu.pending_h = 0;
    g_cpu.inited = 0;
    LeaveCriticalSection(&g_cpu.cs);
    DeleteCriticalSection(&g_cpu.cs);
}

static int cpu_acquire(cw_frame_desc* out)
{
    if (!out || out->size < sizeof(cw_frame_desc)) return CW_ERR_INVALID;
    if (!g_cpu.inited) return CW_ERR_CLOSED;

    EnterCriticalSection(&g_cpu.cs);
    cpu_apply_pending_locked();
    int slot = -1;
    for (int i = 0; i < 2; ++i) {
        if (g_cpu.slots[i].state == 0) { slot = i; break; }
    }
    if (slot < 0) {
        LeaveCriticalSection(&g_cpu.cs);
        return CW_ERR_BUSY;   /* 两槽都在用：调用方跳过本帧 */
    }
    cpu_slot* s = &g_cpu.slots[slot];
    /* 绝不把旧尺寸的槽交给渲染线程：pending 目标（或当前窗口尺寸）与槽不符时就地改尺寸。
     * 否则渲染线程按新布局往旧尺寸缓冲里画、帧被 present 丢弃，窗口会永久停在旧画面（v1.44）。 */
    int32_t tw = g_cpu.pending_w > 0 ? g_cpu.pending_w : g_cpu.w;
    int32_t th = g_cpu.pending_h > 0 ? g_cpu.pending_h : g_cpu.h;
    if (tw > 0 && th > 0 && (s->w != tw || s->h != th)) {
        g_cpu.w = tw;
        g_cpu.h = th;
        cpu_fill_bmi_locked();
        if (!cpu_resize_slot_locked(s)) {
            LeaveCriticalSection(&g_cpu.cs);
            return CW_ERR_NOMEM;
        }
        g_cpu.pending_w = g_cpu.pending_h = 0;
    }
    s->state = 1;
    s->has_dirty = 0;
    s->clip_on = 0;
    out->abi_version = CW_ABI_VERSION;
    out->slot = (uint32_t)slot;
    out->width = s->w;
    out->height = s->h;
    out->stride = s->stride;
    out->format = CW_FMT_BGRA8;
    out->pixels = s->pixels;
    LeaveCriticalSection(&g_cpu.cs);
    return CW_OK;
}

static int cpu_submit(uint32_t slot)
{
    if (!g_cpu.inited) return CW_ERR_CLOSED;
    if (slot > 1) return CW_ERR_INVALID;
    EnterCriticalSection(&g_cpu.cs);
    if (g_cpu.slots[slot].state != 1) {
        LeaveCriticalSection(&g_cpu.cs);
        return CW_ERR_INVALID;
    }
    g_cpu.slots[slot].state = 2;
    g_cpu.slots[slot].has_dirty = 0;   /* 整帧提交：呈现时全量贴图 */
    LeaveCriticalSection(&g_cpu.cs);
    return CW_OK;
}

static int cpu_submit_rect(uint32_t slot, int32_t dx, int32_t dy, int32_t dw, int32_t dh)
{
    int st = cpu_submit(slot);
    if (st != CW_OK) return st;
    EnterCriticalSection(&g_cpu.cs);
    cpu_slot* s = &g_cpu.slots[slot];
    if (dx < 0) { dw += dx; dx = 0; }
    if (dy < 0) { dh += dy; dy = 0; }
    if (dx + dw > s->w) dw = s->w - dx;
    if (dy + dh > s->h) dh = s->h - dy;
    if (dw <= 0 || dh <= 0) {
        s->state = 2;
        s->has_dirty = 0;
    } else {
        s->dirty_x = dx;
        s->dirty_y = dy;
        s->dirty_w = dw;
        s->dirty_h = dh;
        s->has_dirty = 1;
    }
    LeaveCriticalSection(&g_cpu.cs);
    return CW_OK;
}

static int cpu_release(uint32_t slot)
{
    if (!g_cpu.inited) return CW_ERR_CLOSED;
    if (slot > 1) return CW_ERR_INVALID;
    EnterCriticalSection(&g_cpu.cs);
    if (g_cpu.slots[slot].state != 1) {
        LeaveCriticalSection(&g_cpu.cs);
        return CW_ERR_INVALID;   /* 只有 acquire 持有者能释放；重复释放/提交后释放都拒绝 */
    }
    g_cpu.slots[slot].state = 0;
    cpu_apply_pending_locked();
    LeaveCriticalSection(&g_cpu.cs);
    return CW_OK;
}

static void cpu_resize(int32_t w, int32_t h)
{
    if (!g_cpu.inited || w <= 0 || h <= 0) return;
    EnterCriticalSection(&g_cpu.cs);
    if (w == g_cpu.w && h == g_cpu.h) {
        g_cpu.pending_w = g_cpu.pending_h = 0;
        LeaveCriticalSection(&g_cpu.cs);
        return;
    }
    /* 已提交但还没呈现的帧是按旧几何画的：直接丢弃，否则 acquire 可能把旧尺寸的
     * 槽交给渲染线程（按新布局画进去被裁剪），present 又按旧尺寸贴图，
     * 窗口上就留下永久的错位色带（v1.43）。丢弃后渲染线程会据 WINDOW_RESIZE 重画。 */
    for (int i = 0; i < 2; ++i) {
        if (g_cpu.slots[i].state == 2) {
            g_cpu.slots[i].state = 0;
            g_cpu.slots[i].has_dirty = 0;
        }
    }
    int st = cpu_ensure_locked(w, h);
    if (st == CW_ERR_BUSY) {
        g_cpu.pending_w = w; g_cpu.pending_h = h;   /* 不丢尺寸：槽空闲后由 acquire/release/present 补做 */
    }
    LeaveCriticalSection(&g_cpu.cs);
}

static int cpu_debug_present(void)
{
    static int flag = -1;
    if (flag < 0) {
        const char* v = getenv("CW_DEBUG_PRESENT");
        flag = (v && v[0] == '1') ? 1 : 0;
    }
    return flag;
}

static void cpu_dump_ppm(const cpu_slot* s, const char* path)
{
    FILE* f = fopen(path, "wb");
    if (!f) return;
    fprintf(f, "P6\n%d %d\n255\n", (int)s->w, (int)s->h);
    for (int32_t y = 0; y < s->h; ++y) {
        const unsigned char* row = s->pixels + (size_t)y * s->stride;
        for (int32_t x = 0; x < s->w; ++x) {
            unsigned char rgb[3];
            rgb[0] = row[x * 4 + 2];
            rgb[1] = row[x * 4 + 1];
            rgb[2] = row[x * 4 + 0];
            fwrite(rgb, 1, 3, f);
        }
    }
    fclose(f);
}

/* 顶朝下（biHeight<0）DIB 的贴图入口。
 * 实测（V54）：GDI 的 StretchDIBits / SetDIBitsToDevice 处理顶朝下 DIB 时，源 rect 的 y
 * 仍按“从底部算起”解释——传 ySrc=dy 实际取到的是 h-dy-rh 起的行。整帧贴图因为
 * (0,0,w,h) 翻转后仍是自身，所以一直看不出问题；而局部贴图会把缓冲区底部（渐变偏棕）
 * 的行贴到窗口上部，正是“点按钮/复选框/拖滑块后计数标签变棕色”的成因。
 * 这里把源 y 翻转一次，保证 dst 与 src 指向同一块像素。 */
static void cpu_blit(HDC dc, cpu_slot* s, int32_t dx, int32_t dy, int32_t rw, int32_t rh)
{
    if (rw <= 0 || rh <= 0) return;
    if (getenv("CW_DEBUG_DUMP") != NULL) {
        static int dumped = 0;
        char path[256];
        snprintf(path, sizeof(path), "cw_slot%d_%d.ppm", (int)(s - g_cpu.slots), dumped);
        if (dumped < 4) {
            cpu_dump_ppm(s, path);
            ++dumped;
        }
    }
    int32_t src_y = s->h - dy - rh;
    if (src_y < 0) src_y = 0;
    SetDIBitsToDevice(dc, dx, dy, (UINT)rw, (UINT)rh,
                      dx, src_y, 0, (UINT)s->h,
                      s->pixels, &g_cpu.bmi, DIB_RGB_COLORS);
}

static void cpu_present(void* hwnd)
{
    HWND h = (HWND)hwnd;
    if (!g_cpu.inited || !h) return;
    HDC dc = GetDC(h);
    if (!dc) return;

    RECT cr;
    GetClientRect(h, &cr);
    int32_t cw = cr.right - cr.left;
    int32_t ch = cr.bottom - cr.top;

    EnterCriticalSection(&g_cpu.cs);
    if (cpu_debug_present()) {
        fprintf(stderr, "[cpu] present client=%dx%d bmp=%dx%d s0=%d(%dx%d,d=%d @%d,%d,%d,%d) s1=%d(%dx%d,d=%d @%d,%d,%d,%d)\n",
                (int)cw, (int)ch, (int)g_cpu.w, (int)g_cpu.h,
                g_cpu.slots[0].state, (int)g_cpu.slots[0].w, (int)g_cpu.slots[0].h,
                g_cpu.slots[0].has_dirty,
                (int)g_cpu.slots[0].dirty_x, (int)g_cpu.slots[0].dirty_y,
                (int)g_cpu.slots[0].dirty_w, (int)g_cpu.slots[0].dirty_h,
                g_cpu.slots[1].state, (int)g_cpu.slots[1].w, (int)g_cpu.slots[1].h,
                g_cpu.slots[1].has_dirty,
                (int)g_cpu.slots[1].dirty_x, (int)g_cpu.slots[1].dirty_y,
                (int)g_cpu.slots[1].dirty_w, (int)g_cpu.slots[1].dirty_h);
    }
    for (int i = 0; i < 2; ++i) {
        cpu_slot* s = &g_cpu.slots[i];
        if (s->state != 2) continue;
        int32_t dw = s->w < cw ? s->w : cw;
        int32_t dh = s->h < ch ? s->h : ch;
        if (s->w != g_cpu.w || s->h != g_cpu.h) {
            /* 槽尺寸与当前 BITMAPINFO 不一致：像素缓冲会被误读，丢弃这一帧等重画 */
            s->state = 0;
            s->has_dirty = 0;
            ++g_dropped_frames;   /* 让平台层请求一次重绘 */
            continue;
        }
        if (s->has_dirty) {
            int32_t dx = s->dirty_x, dy = s->dirty_y;
            int32_t rw = s->dirty_w, rh = s->dirty_h;
            if (dx + rw > dw) rw = dw - dx;
            if (dy + rh > dh) rh = dh - dy;
            if (rw > 0 && rh > 0) {
                cpu_blit(dc, s, dx, dy, rw, rh);
            }
            s->has_dirty = 0;
        } else if (dw > 0 && dh > 0) {
            cpu_blit(dc, s, 0, 0, dw, dh);
        }
        s->state = 0;   /* 呈现即归还 */
        s->has_dirty = 0;
    }
    cpu_apply_pending_locked();
    LeaveCriticalSection(&g_cpu.cs);
    ReleaseDC(h, dc);
}

/* 文本光栅（MVP 占位）：GDI TextOut 画进 DIB section。
 * 字体/度量/抗锯齿属 C 层（§5.3 FontProvider）；Phase 1 换 HarfBuzz/Skia。 */
static cw_status cpu_text(uint32_t slot, int32_t x, int32_t y, int32_t px,
                          const char* utf8, uint32_t color)
{
    if (!g_cpu.inited || slot > 1 || !utf8 || px <= 0) return CW_ERR_INVALID;
    EnterCriticalSection(&g_cpu.cs);
    cpu_slot* s = &g_cpu.slots[slot];
    if (s->state != 1 || !s->hbm) {
        LeaveCriticalSection(&g_cpu.cs);
        return CW_ERR_INVALID;              /* 只有 acquire 持有者能在 submit 前画 */
    }
    if (x < 0) x = 0;
    if (y < 0) y = 0;
    if (x >= s->w || y >= s->h) {
        LeaveCriticalSection(&g_cpu.cs);
        return CW_OK;                        /* 完全在帧外：直接丢弃 */
    }

    wchar_t wbuf[512];
    int wn = MultiByteToWideChar(CP_UTF8, 0, utf8, -1, wbuf, 512);
    if (wn <= 0) {
        LeaveCriticalSection(&g_cpu.cs);
        return CW_ERR_INVALID;
    }

    HDC mem = CreateCompatibleDC(NULL);
    if (!mem) {
        LeaveCriticalSection(&g_cpu.cs);
        return CW_ERR_NOMEM;
    }
    HGDIOBJ oldbmp = SelectObject(mem, s->hbm);
    HFONT font = CreateFontW(-px, 0, 0, 0, FW_NORMAL, FALSE, FALSE, FALSE,
                             DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS,
                             ANTIALIASED_QUALITY, DEFAULT_PITCH | FF_DONTCARE,
                             L"Microsoft YaHei UI");
    HGDIOBJ oldfont = font ? SelectObject(mem, font) : NULL;

    SetBkMode(mem, TRANSPARENT);
    SetTextColor(mem, RGB((color >> 16) & 0xFFu, (color >> 8) & 0xFFu, color & 0xFFu));
    if (s->clip_on) {
        /* ETO_CLIPPED + 矩形：让 GDI 自己裁掉越界部分（滚动容器边界上的半行） */
        RECT rc;
        rc.left = s->clip_x;
        rc.top = s->clip_y;
        rc.right = s->clip_x + s->clip_w;
        rc.bottom = s->clip_y + s->clip_h;
        ExtTextOutW(mem, x, y, ETO_CLIPPED, &rc, wbuf, (UINT)(wn - 1), NULL);
    } else {
        TextOutW(mem, x, y, wbuf, wn - 1);
    }

    if (oldfont) SelectObject(mem, oldfont);
    if (font) DeleteObject(font);
    SelectObject(mem, oldbmp);
    DeleteDC(mem);
    LeaveCriticalSection(&g_cpu.cs);
    return CW_OK;
}
void cw_render_cpu_clip(uint32_t slot, int32_t x, int32_t y, int32_t w, int32_t h)
{
    if (!g_cpu.inited || slot > 1) return;
    EnterCriticalSection(&g_cpu.cs);
    cpu_slot* s = &g_cpu.slots[slot];
    if (w <= 0 || h <= 0) {
        s->clip_on = 0;
    } else {
        s->clip_on = 1;
        s->clip_x = x;
        s->clip_y = y;
        s->clip_w = w;
        s->clip_h = h;
    }
    LeaveCriticalSection(&g_cpu.cs);
}

static cw_status cpu_fill_rect(uint32_t slot, int32_t x, int32_t y, int32_t w, int32_t h, uint32_t color)
{
    if (!g_cpu.inited || slot > 1) return CW_ERR_INVALID;
    EnterCriticalSection(&g_cpu.cs);
    cpu_slot* s = &g_cpu.slots[slot];
    if (s->state != 1 || !s->pixels || s->stride <= 0) {
        LeaveCriticalSection(&g_cpu.cs);
        return CW_ERR_INVALID;
    }
    int32_t x0 = x < 0 ? 0 : x;
    int32_t y0 = y < 0 ? 0 : y;
    int32_t x1 = x + w; if (x1 > s->w) x1 = s->w;
    int32_t y1 = y + h; if (y1 > s->h) y1 = s->h;
    if (s->clip_on) {
        if (x0 < s->clip_x) x0 = s->clip_x;
        if (y0 < s->clip_y) y0 = s->clip_y;
        if (x1 > s->clip_x + s->clip_w) x1 = s->clip_x + s->clip_w;
        if (y1 > s->clip_y + s->clip_h) y1 = s->clip_y + s->clip_h;
    }
    if (x0 >= x1 || y0 >= y1) { LeaveCriticalSection(&g_cpu.cs); return CW_OK; }
    for (int32_t yy = y0; yy < y1; yy++) {
        uint32_t* row = (uint32_t*)s->pixels + (size_t)yy * (s->stride / 4);
        for (int32_t xx = x0; xx < x1; xx++) row[xx] = color;
    }
    LeaveCriticalSection(&g_cpu.cs);
    return CW_OK;
}
const cw_render_backend cw_render_cpu = {
    "cpu",
    cpu_init,
    cpu_shutdown,
    cpu_acquire,
    cpu_submit,
    cpu_submit_rect,
    cpu_release,
    cpu_resize,
    cpu_present,
    cpu_text,
    cpu_fill_rect,
};









