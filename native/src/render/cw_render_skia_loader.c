/* 苍梧 GUI —— Skia 后端加载器（C）。
 * 不链接 Skia；运行时 LoadLibrary("cw_skia.dll")，缺失则视为后端不可用，
 * 由 cw_win32.c 回退到 CPU 后端并打印原因。 */
#include <windows.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include "cw/abi.h"
#include "cw_render.h"

typedef int  (*skia_init_t)(void);
typedef void (*skia_void_t)(void);
typedef int  (*skia_resize_t)(int, int);
typedef int  (*skia_acquire_t)(cw_frame_desc*);
typedef int  (*skia_slot_t)(uint32_t);
typedef void (*skia_present_t)(HWND);
typedef int  (*skia_fill_t)(uint32_t, int, int, int, int, uint32_t);
typedef int  (*skia_text_t)(uint32_t, int, int, int, const char*, uint32_t);

static HMODULE g_dll;
static skia_init_t p_init;
static skia_void_t p_shutdown;
static skia_resize_t p_resize;
static skia_acquire_t p_acquire;
static skia_slot_t p_submit, p_release;
static skia_present_t p_present;
static skia_fill_t p_fill;
static skia_text_t p_text;
static int g_ready;

static int load(void) {
    if (g_dll) return g_ready;
    g_dll = LoadLibraryA("cw_skia.dll");
    if (!g_dll) {
        fprintf(stderr, "[cangwu] backend=skia: cw_skia.dll not found, fallback to cpu\n");
        return 0;
    }
    p_init = (skia_init_t)GetProcAddress(g_dll, "cw_skia_init");
    p_shutdown = (skia_void_t)GetProcAddress(g_dll, "cw_skia_shutdown");
    p_resize = (skia_resize_t)GetProcAddress(g_dll, "cw_skia_resize");
    p_acquire = (skia_acquire_t)GetProcAddress(g_dll, "cw_skia_acquire");
    p_submit = (skia_slot_t)GetProcAddress(g_dll, "cw_skia_submit");
    p_release = (skia_slot_t)GetProcAddress(g_dll, "cw_skia_release");
    p_present = (skia_present_t)GetProcAddress(g_dll, "cw_skia_present");
    p_fill = (skia_fill_t)GetProcAddress(g_dll, "cw_skia_fill_rect");
    p_text = (skia_text_t)GetProcAddress(g_dll, "cw_skia_text");
    g_ready = p_init && p_shutdown && p_resize && p_acquire && p_submit && p_release && p_present && p_fill && p_text;
    if (!g_ready) fprintf(stderr, "[cangwu] backend=skia: missing exports, fallback to cpu\n");
    return g_ready;
}

static int sk_init(void* hwnd, int32_t w, int32_t h) {
    (void)hwnd; (void)w; (void)h;
    if (!load()) return CW_ERR_UNSUPPORTED;
    p_init();
    return CW_OK;
}
static void sk_shutdown(void) { if (g_ready) p_shutdown(); }
static cw_status sk_acquire(cw_frame_desc* out) { return g_ready ? (cw_status)p_acquire(out) : CW_ERR_UNSUPPORTED; }
static cw_status sk_submit(uint32_t slot) { return g_ready ? (cw_status)p_submit(slot) : CW_ERR_UNSUPPORTED; }
static cw_status sk_release(uint32_t slot) { return g_ready ? (cw_status)p_release(slot) : CW_ERR_UNSUPPORTED; }
static void sk_resize(int32_t w, int32_t h) { if (g_ready) p_resize(w, h); }
static void sk_present(void* hwnd) { if (g_ready) p_present((HWND)hwnd); }
static cw_status sk_fill(uint32_t slot, int32_t x, int32_t y, int32_t w, int32_t h, uint32_t color) {
    return g_ready ? (cw_status)p_fill(slot, x, y, w, h, color) : CW_ERR_UNSUPPORTED;
}
static cw_status sk_text(uint32_t slot, int32_t x, int32_t y, int32_t px, const char* utf8, uint32_t color) {
    return g_ready ? (cw_status)p_text(slot, x, y, px, utf8, color) : CW_ERR_UNSUPPORTED;
}

const cw_render_backend cw_render_skia = {
    "skia",
    sk_init, sk_shutdown, sk_acquire, sk_submit,
    NULL, /* submit_rect：Skia 后端暂不支持脏区，回退整帧 submit */
    sk_release, sk_resize, sk_present,
    sk_text, sk_fill,
};

