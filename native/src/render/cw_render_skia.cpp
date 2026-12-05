// 苍梧 GUI —— Skia 后端（C++，编译为 cw_skia.dll，由 c 侧按需 LoadLibrary）。
// 边界：只有本文件接触 Skia C++ API；导出 C ABI（cw_skia_*），仓颉层不可见。
#define NOMINMAX
#include <windows.h>
#include <stdint.h>
#include "include/core/SkBitmap.h"
#include "include/core/SkCanvas.h"
#include "include/core/SkColor.h"
#include "include/core/SkFont.h"
#include "include/core/SkFontMetrics.h"
#include "include/core/SkFontMgr.h"
#include "include/core/SkImageInfo.h"
#include "include/core/SkPaint.h"
#include "include/core/SkRect.h"
#include "include/core/SkString.h"
#include "include/ports/SkTypeface_win.h"
#include "cw/abi.h"

struct Slot {
    HBITMAP bmp; HDC memdc; void* hdr; uint32_t* px;
    int w, h, stride, state; // 0 free 1 acquired 2 pending
    SkBitmap bitmap;
};
static CRITICAL_SECTION g_cs;
static Slot g_slots[2];
static int g_inited = 0;
static int g_w = 0, g_h = 0;
static sk_sp<SkFontMgr> g_fm;
static sk_sp<SkTypeface> g_tf;

static void ensure(int w, int h) {
    if (w <= 0 || h <= 0) return;
    g_w = w; g_h = h;
    for (int i = 0; i < 2; i++) {
        Slot* s = &g_slots[i];
        if (s->bmp && s->w == w && s->h == h) continue;
        s->w = w; s->h = h; s->stride = w * 4;
        BITMAPINFO bi{}; bi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
        bi.bmiHeader.biWidth = w; bi.bmiHeader.biHeight = -h;
        bi.bmiHeader.biPlanes = 1; bi.bmiHeader.biBitCount = 32; bi.bmiHeader.biCompression = BI_RGB;
        if (s->memdc == nullptr) s->memdc = CreateCompatibleDC(nullptr);
        if (s->bmp) DeleteObject(s->bmp);
        s->bmp = CreateDIBSection(s->memdc, &bi, DIB_RGB_COLORS, &s->hdr, nullptr, 0);
        s->px = (uint32_t*)s->hdr;
        if (s->bmp) SelectObject(s->memdc, s->bmp);
        s->bitmap.installPixels(SkImageInfo::Make(w, h, kBGRA_8888_SkColorType, kPremul_SkAlphaType), s->px, (size_t)s->stride);
    }
}

static SkCanvas* canvas_for(Slot* s) {
    if (!s || !s->bitmap.getPixels()) return nullptr;
    return new SkCanvas(s->bitmap);
}

extern "C" {

__declspec(dllexport) int cw_skia_init(void) {
    InitializeCriticalSection(&g_cs);
    g_inited = 1;
    g_fm = SkFontMgr_New_DirectWrite();
    if (g_fm) g_tf = g_fm->matchFamilyStyle("Microsoft YaHei UI", SkFontStyle());
    return 0;
}

__declspec(dllexport) void cw_skia_shutdown(void) {
    for (int i = 0; i < 2; i++) {
        Slot* s = &g_slots[i];
        if (s->bmp) DeleteObject(s->bmp);
        if (s->memdc) DeleteDC(s->memdc);
        s->bmp = nullptr; s->memdc = nullptr; s->px = nullptr;
    }
    g_inited = 0;
}

__declspec(dllexport) int cw_skia_resize(int w, int h) {
    EnterCriticalSection(&g_cs); ensure(w, h); LeaveCriticalSection(&g_cs);
    return 0;
}

__declspec(dllexport) int cw_skia_acquire(cw_frame_desc* out) {
    if (!g_inited || !out || out->size != sizeof(cw_frame_desc)) return CW_ERR_INVALID;
    EnterCriticalSection(&g_cs);
    ensure(g_w, g_h);
    for (uint32_t i = 0; i < 2; i++) {
        Slot* s = &g_slots[i];
        if (s->state == 0 && s->px) {
            s->state = 1;
            out->slot = i; out->width = s->w; out->height = s->h;
            out->stride = s->stride; out->format = 0; out->pixels = s->px;
            LeaveCriticalSection(&g_cs);
            return CW_OK;
        }
    }
    LeaveCriticalSection(&g_cs);
    return CW_ERR_BUSY;
}

__declspec(dllexport) int cw_skia_submit(uint32_t slot) {
    EnterCriticalSection(&g_cs);
    Slot* s = slot < 2 ? &g_slots[slot] : nullptr;
    int rc = (!s || s->state != 1) ? CW_ERR_INVALID : CW_OK;
    if (rc == CW_OK) s->state = 2;
    LeaveCriticalSection(&g_cs);
    return rc;
}

__declspec(dllexport) int cw_skia_release(uint32_t slot) {
    EnterCriticalSection(&g_cs);
    Slot* s = slot < 2 ? &g_slots[slot] : nullptr;
    int rc = (!s || s->state != 1) ? CW_ERR_INVALID : CW_OK;
    if (rc == CW_OK) s->state = 0;
    LeaveCriticalSection(&g_cs);
    return rc;
}

__declspec(dllexport) void cw_skia_present(HWND hwnd) {
    EnterCriticalSection(&g_cs);
    Slot* s = nullptr;
    for (int i = 0; i < 2; i++) if (g_slots[i].state == 2) { s = &g_slots[i]; break; }
    if (!s) { LeaveCriticalSection(&g_cs); return; }
    RECT cr; GetClientRect(hwnd, &cr);
    int cw = cr.right, ch = cr.bottom;
    int w = s->w < cw ? s->w : cw;
    int h = s->h < ch ? s->h : ch;
    BITMAPINFO bi{}; bi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    bi.bmiHeader.biWidth = s->w; bi.bmiHeader.biHeight = -s->h;
    bi.bmiHeader.biPlanes = 1; bi.bmiHeader.biBitCount = 32; bi.bmiHeader.biCompression = BI_RGB;
    HDC dc = GetDC(hwnd);
    SetStretchBltMode(dc, COLORONCOLOR);
    StretchDIBits(dc, 0, 0, w, h, 0, 0, w, h, s->px, &bi, DIB_RGB_COLORS, SRCCOPY);
    ReleaseDC(hwnd, dc);
    s->state = 0;
    LeaveCriticalSection(&g_cs);
}

__declspec(dllexport) int cw_skia_fill_rect(uint32_t slot, int x, int y, int w, int h, uint32_t color) {
    EnterCriticalSection(&g_cs);
    Slot* s = slot < 2 ? &g_slots[slot] : nullptr;
    SkCanvas* cv = (s && s->state == 1) ? canvas_for(s) : nullptr;
    if (!cv) { LeaveCriticalSection(&g_cs); return CW_ERR_INVALID; }
    SkPaint p; p.setColor(color); p.setStyle(SkPaint::kFill_Style);
    cv->drawRect(SkRect::MakeXYWH(x, y, w, h), p);
    delete cv;
    LeaveCriticalSection(&g_cs);
    return CW_OK;
}

__declspec(dllexport) int cw_skia_text(uint32_t slot, int x, int y, int px, const char* utf8, uint32_t color) {
    EnterCriticalSection(&g_cs);
    Slot* s = slot < 2 ? &g_slots[slot] : nullptr;
    SkCanvas* cv = (s && s->state == 1) ? canvas_for(s) : nullptr;
    if (!cv) { LeaveCriticalSection(&g_cs); return CW_ERR_INVALID; }
    SkFont font(g_tf, (float)px);
    font.setEdging(SkFont::Edging::kAntiAlias);
    SkPaint p; p.setColor(color);
    SkFontMetrics fm;
    font.getMetrics(&fm);
    float baseline = (float)y - fm.fAscent;   /* GDI TextOut 的 y 是文本顶，Skia 画的是基线 */
    cv->drawSimpleText(utf8, strlen(utf8), SkTextEncoding::kUTF8, (float)x, baseline, font, p);
    delete cv;
    LeaveCriticalSection(&g_cs);
    return CW_OK;
}

}









