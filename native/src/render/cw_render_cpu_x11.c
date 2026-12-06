/* native/src/render/cw_render_cpu_x11.c —— Linux CPU 光栅后端（XImage 帧槽）
 *
 * 对应设计文档 §5.3「渲染 = Window + XImage 帧槽」。帧槽是普通堆内存（BGRA8），
 * 由 cw_x11.c 的 UI 线程用 XCreateImage/XPutImage 搬到窗口上。
 *
 * 与 Windows 版 cw_render_cpu.c 的差异：
 *   - Win32 用 CreateDIBSection/GDI 贴图，这里是 malloc 内存；
 *   - 文字本来走 GDI TextOutW，这里改走 FreeType（cw_text_ft.c），
 *     这样后端与平台完全解耦，X11/Wayland 可共用；
 *   - slot 尺寸变化时直接 realloc（内存帧没有 GDI 对象），无需 pending resize 链，
 *     但仍保留「借用中的 slot 不 resize」的语义以对齐 Windows。
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <pthread.h>

#include <X11/Xlib.h>
#include <X11/Xutil.h>

#include "cw/abi.h"
#include "cw_render.h"
#include "cw_x11.h"
#include "cw_text_ft.h"

#define CW_CPU_SLOTS 2

typedef struct cpu_slot {
    uint8_t* pixels;
    int32_t  w;
    int32_t  h;
    int32_t  stride;
    uint32_t state;   /* 0 空闲 / 1 已借出 / 2 就绪 */
    /* 脏区按槽保存：两槽先后提交时若共用一份全局脏区，先提交的帧会按
     * 后一帧的脏区贴图，屏幕上出现错位色带（v1.43 修复）。 */
    int has_dirty;
    int32_t dx, dy, dw, dh;
    /* 帧内裁剪（v1.57）：滚动容器子节点必须裁到视口内 */
    int clip_on;
    int32_t cx, cy, cw, ch;
} cpu_slot;

static struct {
    pthread_mutex_t mu;
    int inited;
    int32_t w;
    int32_t h;
    int32_t pending_w;
    int32_t pending_h;
    cpu_slot slots[CW_CPU_SLOTS];
} g_cpu = {
    .mu = PTHREAD_MUTEX_INITIALIZER,
    .inited = 0,
    .w = 0, .h = 0,
    .pending_w = 0, .pending_h = 0
};

/* 因几何不符被丢弃的帧数：平台层据此补发 resize 事件，逼上层整帧重画（v1.44）。 */
static int g_dropped_frames;

int cw_render_dropped_frames(void)
{
    return g_dropped_frames;
}

static inline void clip_rect(int32_t* x, int32_t* y, int32_t* w, int32_t* h,
                             int32_t cw, int32_t ch)
{
    if (*x < 0) { *w += *x; *x = 0; }
    if (*y < 0) { *h += *y; *y = 0; }
    if (*x + *w > cw) *w = cw - *x;
    if (*y + *h > ch) *h = ch - *y;
    if (*w < 0) *w = 0;
    if (*h < 0) *h = 0;
}

static int slot_resize(cpu_slot* s, int32_t w, int32_t h)
{
    if (w <= 0 || h <= 0) return 0;
    if (s->w == w && s->h == h && s->pixels) return 1;
    size_t bytes = (size_t)w * (size_t)h * 4u;
    uint8_t* p = (uint8_t*)realloc(s->pixels, bytes);
    if (!p) {
        fprintf(stderr, "[cangwu] cpu backend: realloc failed (%dx%d)\n", w, h);
        return 0;
    }
    s->pixels = p;
    s->w = w;
    s->h = h;
    s->stride = w * 4;
    return 1;
}

static int cpu_init(void* hwnd, int32_t w, int32_t h)
{
    (void)hwnd;
    if (w <= 0 || h <= 0) return CW_ERR_INVALID;
    pthread_mutex_lock(&g_cpu.mu);
    if (!g_cpu.inited) {
        for (int i = 0; i < CW_CPU_SLOTS; ++i) {
            g_cpu.slots[i].pixels = NULL;
            g_cpu.slots[i].w = g_cpu.slots[i].h = g_cpu.slots[i].stride = 0;
            g_cpu.slots[i].state = 0;
            g_cpu.slots[i].has_dirty = 0;
        }
        g_cpu.inited = 1;
    }
    g_cpu.w = w;
    g_cpu.h = h;
    g_cpu.pending_w = 0;
    g_cpu.pending_h = 0;
    int ok = slot_resize(&g_cpu.slots[0], w, h) && slot_resize(&g_cpu.slots[1], w, h);
    pthread_mutex_unlock(&g_cpu.mu);
    if (!ok) return CW_ERR_NOMEM;
    /* 一律浅灰背景，避免未渲染区域出现黑块/花屏 */
    for (int i = 0; i < CW_CPU_SLOTS; ++i) {
        memset(g_cpu.slots[i].pixels, 0xE8, (size_t)g_cpu.slots[i].stride * (size_t)g_cpu.slots[i].h);
    }
    if (getenv("CW_DEBUG_RENDER")) {
        fprintf(stderr, "[cangwu] cpu backend init %dx%d (linux)\n", w, h);
    }
    return CW_OK;
}

static void cpu_shutdown(void)
{
    pthread_mutex_lock(&g_cpu.mu);
    for (int i = 0; i < CW_CPU_SLOTS; ++i) {
        free(g_cpu.slots[i].pixels);
        g_cpu.slots[i].pixels = NULL;
        g_cpu.slots[i].w = g_cpu.slots[i].h = g_cpu.slots[i].stride = 0;
        g_cpu.slots[i].state = 0;
        g_cpu.slots[i].has_dirty = 0;
    }
    g_cpu.inited = 0;
    pthread_mutex_unlock(&g_cpu.mu);
}

static cw_status cpu_acquire(cw_frame_desc* desc)
{
    if (!desc) return CW_ERR_INVALID;
    pthread_mutex_lock(&g_cpu.mu);
    if (!g_cpu.inited) { pthread_mutex_unlock(&g_cpu.mu); return CW_ERR_CLOSED; }

    /* 渲染线程与主线程并发时先把所有空闲槽对齐到目标尺寸：绝不把旧尺寸的槽交出去，
     * 否则渲染线程按新布局往旧缓冲里画、帧被 present 丢弃，窗口会停在旧画面（v1.44）。 */
    int32_t tw = g_cpu.pending_w > 0 ? g_cpu.pending_w : g_cpu.w;
    int32_t th = g_cpu.pending_h > 0 ? g_cpu.pending_h : g_cpu.h;
    if (tw > 0 && th > 0) {
        for (int i = 0; i < CW_CPU_SLOTS; ++i) {
            cpu_slot* fs = &g_cpu.slots[i];
            if (fs->state == 0 && (fs->w != tw || fs->h != th)) {
                slot_resize(fs, tw, th);
            }
        }
        g_cpu.w = tw;
        g_cpu.h = th;
        g_cpu.pending_w = g_cpu.pending_h = 0;
    }

    for (int i = 0; i < CW_CPU_SLOTS; ++i) {
        cpu_slot* s = &g_cpu.slots[i];
        if (s->state != 0 || !s->pixels) continue;
        if (g_cpu.w != s->w || g_cpu.h != s->h) slot_resize(s, g_cpu.w, g_cpu.h);
        s->state = 1;
    s->clip_on = 0;
        s->has_dirty = 0;
        desc->size = (uint32_t)sizeof(*desc);
        desc->abi_version = CW_ABI_VERSION;
        desc->slot = (uint32_t)i;
        desc->width = s->w;
        desc->height = s->h;
        desc->stride = s->stride;
        desc->format = CW_FMT_BGRA8;
        desc->pixels = s->pixels;
        desc->reserved = 0;
        pthread_mutex_unlock(&g_cpu.mu);
        return CW_OK;
    }
    pthread_mutex_unlock(&g_cpu.mu);
    return CW_ERR_BUSY;
}

static cw_status cpu_submit(uint32_t slot)
{
    if (slot >= CW_CPU_SLOTS) return CW_ERR_INVALID;
    pthread_mutex_lock(&g_cpu.mu);
    cpu_slot* s = &g_cpu.slots[slot];
    if (s->state != 1) { pthread_mutex_unlock(&g_cpu.mu); return CW_ERR_INVALID; }
    s->state = 2;
    s->has_dirty = 0;   /* 整帧提交：呈现时全量贴图 */
    pthread_mutex_unlock(&g_cpu.mu);
    return CW_OK;
}

static cw_status cpu_submit_rect(uint32_t slot, int32_t x, int32_t y, int32_t w, int32_t h)
{
    if (slot >= CW_CPU_SLOTS) return CW_ERR_INVALID;
    pthread_mutex_lock(&g_cpu.mu);
    cpu_slot* s = &g_cpu.slots[slot];
    if (s->state != 1) { pthread_mutex_unlock(&g_cpu.mu); return CW_ERR_INVALID; }
    int32_t cwv = s->w, chv = s->h;
    int32_t dx = x, dy = y, dw = w, dh = h;
    clip_rect(&dx, &dy, &dw, &dh, cwv, chv);
    s->state = 2;
    if (dw > 0 && dh > 0) {
        s->dx = dx; s->dy = dy; s->dw = dw; s->dh = dh;
        s->has_dirty = 1;
    } else {
        s->has_dirty = 0;
    }
    pthread_mutex_unlock(&g_cpu.mu);
    return CW_OK;
}

static cw_status cpu_release(uint32_t slot)
{
    if (slot >= CW_CPU_SLOTS) return CW_ERR_INVALID;
    pthread_mutex_lock(&g_cpu.mu);
    cpu_slot* s = &g_cpu.slots[slot];
    if (s->state != 1) { pthread_mutex_unlock(&g_cpu.mu); return CW_ERR_INVALID; }
    s->state = 0;
    if (g_cpu.pending_w > 0 && g_cpu.pending_h > 0) {
        slot_resize(s, g_cpu.pending_w, g_cpu.pending_h);
        g_cpu.w = g_cpu.pending_w;
        g_cpu.h = g_cpu.pending_h;
        g_cpu.pending_w = g_cpu.pending_h = 0;
    }
    pthread_mutex_unlock(&g_cpu.mu);
    return CW_OK;
}

static void cpu_resize(int32_t w, int32_t h)
{
    if (w <= 0 || h <= 0) return;
    pthread_mutex_lock(&g_cpu.mu);
    /* 旧几何的已提交帧直接丢弃：交给渲染线程按新尺寸重画（v1.43）。 */
    for (int i = 0; i < CW_CPU_SLOTS; ++i) {
        if (g_cpu.slots[i].state == 2) {
            g_cpu.slots[i].state = 0;
            g_cpu.slots[i].has_dirty = 0;
        }
    }
    g_cpu.pending_w = w;
    g_cpu.pending_h = h;
    int busy = 0;
    for (int i = 0; i < CW_CPU_SLOTS; ++i) if (g_cpu.slots[i].state != 0) busy = 1;
    if (!busy) {
        for (int i = 0; i < CW_CPU_SLOTS; ++i) slot_resize(&g_cpu.slots[i], w, h);
        g_cpu.w = w;
        g_cpu.h = h;
        g_cpu.pending_w = g_cpu.pending_h = 0;
    }
    pthread_mutex_unlock(&g_cpu.mu);
}

static void cpu_present(void* hwnd)
{
    const cw_x11_surface* surf = (const cw_x11_surface*)hwnd;
    if (!surf || !surf->dpy || !surf->win) return;

    pthread_mutex_lock(&g_cpu.mu);
    if (!g_cpu.inited) { pthread_mutex_unlock(&g_cpu.mu); return; }

    /* 窗口逻辑尺寸 = 我们初始化的尺寸（不跟随 ConfigureNotify 缩放像素）。
     * 取渲染线程写入的最新尺寸作为上限，避免读越界。 */
    int32_t w = g_cpu.w, h = g_cpu.h;

    Display* dpy = surf->dpy;
    for (int i = 0; i < CW_CPU_SLOTS; ++i) {
        cpu_slot* s = &g_cpu.slots[i];
        if (s->state != 2 || !s->pixels) continue;
        if (s->w != w || s->h != h) {
            /* 槽尺寸与窗口尺寸不一致：旧几何的像素不能按新尺寸贴出去（会错位成色带） */
            s->state = 0;
            s->has_dirty = 0;
            ++g_dropped_frames;   /* 让平台层补发一次 resize，逼上层整帧重画 */
            continue;
        }
        int32_t px = 0, py = 0, pw = w, ph = h;
        if (s->has_dirty) {
            px = s->dx; py = s->dy; pw = s->dw; ph = s->dh;
        }
        clip_rect(&px, &py, &pw, &ph, w, h);
        s->has_dirty = 0;
        if (pw <= 0 || ph <= 0) { s->state = 0; continue; }

        XImage* img = XCreateImage(dpy, surf->visual, (unsigned)surf->depth, ZPixmap, 0,
                                   (char*)s->pixels, (unsigned)w, (unsigned)h, 32, s->stride);
        if (!img) {
            s->state = 0;
            continue;
        }
        XPutImage(dpy, surf->win, DefaultGC(dpy, surf->screen), img,
                  (int)px, (int)py, (int)px, (int)py, (unsigned)pw, (unsigned)ph);
        /* 只销毁 XImage 结构，像素缓冲区归帧槽所有 */
        img->data = NULL;
        XDestroyImage(img);
        s->state = 0;
    }
    pthread_mutex_unlock(&g_cpu.mu);
    XFlush(dpy);
}

void cw_render_cpu_clip(uint32_t slot, int32_t x, int32_t y, int32_t w, int32_t h)
{
    if (slot >= CW_CPU_SLOTS) return;
    pthread_mutex_lock(&g_cpu.mu);
    cpu_slot* s = &g_cpu.slots[slot];
    if (w <= 0 || h <= 0) {
        s->clip_on = 0;
    } else {
        s->clip_on = 1;
        s->cx = x;
        s->cy = y;
        s->cw = w;
        s->ch = h;
    }
    pthread_mutex_unlock(&g_cpu.mu);
}

static cw_status cpu_fill_rect(uint32_t slot, int32_t x, int32_t y, int32_t w, int32_t h,
                               uint32_t color)
{
    if (slot >= CW_CPU_SLOTS) return CW_ERR_INVALID;
    pthread_mutex_lock(&g_cpu.mu);
    cpu_slot* s = &g_cpu.slots[slot];
    if (s->state != 1 || !s->pixels) { pthread_mutex_unlock(&g_cpu.mu); return CW_ERR_INVALID; }
    int32_t px = x, py = y, pw = w, ph = h;
    clip_rect(&px, &py, &pw, &ph, s->w, s->h);
    if (s->clip_on) {
        int32_t x1 = px + pw;
        int32_t y1 = py + ph;
        if (px < s->cx) px = s->cx;
        if (py < s->cy) py = s->cy;
        if (x1 > s->cx + s->cw) x1 = s->cx + s->cw;
        if (y1 > s->cy + s->ch) y1 = s->cy + s->ch;
        pw = x1 - px;
        ph = y1 - py;
    }
    for (int32_t yy = py; yy < py + ph; ++yy) {
        uint32_t* row = (uint32_t*)(s->pixels + (size_t)yy * (size_t)s->stride);
        for (int32_t xx = px; xx < px + pw; ++xx) row[xx] = color;
    }
    pthread_mutex_unlock(&g_cpu.mu);
    return CW_OK;
}

static cw_status cpu_text(uint32_t slot, int32_t x, int32_t y, int32_t px,
                          const char* utf8, uint32_t color)
{
    if (slot >= CW_CPU_SLOTS) return CW_ERR_INVALID;
    pthread_mutex_lock(&g_cpu.mu);
    cpu_slot* s = &g_cpu.slots[slot];
    if (s->state != 1 || !s->pixels) { pthread_mutex_unlock(&g_cpu.mu); return CW_ERR_INVALID; }
    int32_t w = s->w, h = s->h;
    uint8_t* base = s->pixels;
    int32_t stride = s->stride;
    int clip_on = s->clip_on;
    int32_t c0 = s->cx, c1 = s->cy, c2 = s->cx + s->cw, c3 = s->cy + s->ch;
    pthread_mutex_unlock(&g_cpu.mu);

    /* 文本绘制不加锁，交给文本模块自己的互斥锁；帧槽在本线程独占（state==1），安全 */
    cw_text_draw_clip(base, stride, w, h, px, x, y, utf8, color & 0x00FFFFFFu,
                      clip_on ? c0 : -1, clip_on ? c1 : -1, clip_on ? c2 : -1,
                      clip_on ? c3 : -1);
    return CW_OK;
}

const cw_render_backend cw_render_cpu = {
    "cpu-x11",
    cpu_init,
    cpu_shutdown,
    cpu_acquire,
    cpu_submit,
    cpu_submit_rect,
    cpu_release,
    cpu_resize,
    cpu_present,
    cpu_text,
    cpu_fill_rect
};
