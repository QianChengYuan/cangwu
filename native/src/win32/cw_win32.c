/* native/src/win32/cw_win32.c — 苍梧 Win32 平台适配（MVP）
 *
 * 职责：窗口创建、消息泵、输入事件封装、事件队列、剪贴板、DPI 感知、
 *       渲染后端驱动（帧槽）。不承载任何业务/布局/UI 语义（设计文档 §5.3 D4）。
 *
 * 生命周期（修复后）：
 *   - 单实例状态机 0 free / 1 creating / 2 running / 3 closing / 4 closed；
 *   - create 等待 UI 线程建窗完成后才返回（消除 post/create 竞态与首帧 resize 丢失）；
 *   - run 只允许在 2 状态调用；destroy 只允许在 2/3 调用，且拒绝回调内调用；
 *   - destroy 超时（5s）则放弃释放资源并保持 3（closing），绝不对活线程 DeleteCriticalSection。
 *
 * 注意：WM_NCCREATE 必须交还 DefWindowProcW，否则窗口标题不会被设置（实测）。
 */
#define _WIN32_WINNT 0x0A00
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#define _CRT_SECURE_NO_WARNINGS
#include <windows.h>
#include <windowsx.h>
#include <imm.h>
#include <strsafe.h>
#include <stdio.h>
#include <string.h>

#include "cw/abi.h"
#include "cw_render.h"

#define CW_WNDCLASS L"CangwuWindow"
#define CW_MSG_WAKE   (WM_APP + 1)
#define CW_MSG_UIA    (WM_APP + 9)   /* UIA Invoke/Toggle 动作 → 合成点击 */

/* destroy 之后的 API 调用统一返回 CW_ERR_CLOSED，而不是含糊的 INVALID */
#define CW_CLOSED_GUARD() do { if (g_app.state == ST_CLOSED) return CW_ERR_CLOSED; } while (0)
#define CW_MSG_PRESENT (WM_APP + 2)
#define CW_TIMER_MOVE_FLUSH 1
#define CW_QUEUE_SIZE 256

enum { ST_FREE = 0, ST_CREATING = 1, ST_RUNNING = 2, ST_CLOSING = 3, ST_CLOSED = 4 };

typedef struct cw_app {
    HWND hwnd;
    HANDLE thread;
    DWORD thread_id;
    HANDLE ready;                 /* 建窗完成信号 */
    int create_ok;
    CRITICAL_SECTION cs;
    CONDITION_VARIABLE cv;
    cw_event_fn cb;

    cw_event queue[CW_QUEUE_SIZE];
    int head, tail;

    ULONGLONG last_move_ms;    /* WM_MOUSEMOVE 合并：每 8ms 最多一次 */
    int32_t pending_move;
    int32_t pm_x, pm_y;
    int32_t ime_char_skip;     /* IME 上屏后要丢弃的 WM_CHAR 数 */
    uint32_t pending_cmd;
    int64_t pending_arg;

    int quit;
    int presented;
    float scale;
    int state;
    cw_status exit_code;
    wchar_t title[128];
    int w0, h0;                   /* 逻辑像素 */
    int resizable;
    char last_error[256];
} cw_app;

static cw_app g_app;
static const cw_render_backend* g_render = &cw_render_cpu;   /* 可替换后端（§3.2） */
static int g_pending_hi = -1;

static void set_error(const char* msg)
{
    StringCchCopyA(g_app.last_error, sizeof(g_app.last_error), msg ? msg : "");
}

static cw_app* cw_lookup(uint64_t token)
{
    if (token != (uint64_t)(uintptr_t)&g_app) return NULL;
    if (g_app.state != ST_RUNNING && g_app.state != ST_CLOSING) return NULL;
    return &g_app;
}

static int64_t now_ns(void)
{
    LARGE_INTEGER f, c;
    QueryPerformanceFrequency(&f);
    QueryPerformanceCounter(&c);
    return (int64_t)((double)c.QuadPart * 1e9 / (double)f.QuadPart);
}

static float dpi_scale(HWND h)
{
    if (h) return (float)GetDpiForWindow(h) / 96.0f;
    return (float)GetDpiForSystem() / 96.0f;
}

static void dpi_aware(void)
{
    HMODULE u = GetModuleHandleW(L"user32.dll");
    if (u) {
        FARPROC p = GetProcAddress(u, "SetProcessDpiAwarenessContext");
        if (p) {
            typedef BOOL (WINAPI *fn_dpi_ctx)(HANDLE);
            ((fn_dpi_ctx)p)((HANDLE)-4);   /* PER_MONITOR_AWARE_V2 */
            return;
        }
        if (SetProcessDPIAware()) return;
    }
}

static int to_wide(const char* utf8, wchar_t* out, size_t cap)
{
    if (!utf8) { out[0] = L'\0'; return 0; }
    int n = MultiByteToWideChar(CP_UTF8, 0, utf8, -1, out, (int)cap);
    if (n <= 0) { out[0] = L'\0'; return 0; }
    return 1;
}

/* 把 UTF-8 文本写入系统剪贴板（CF_UNICODETEXT）。空串表示清空。
 * 剪贴板可能被别的进程短暂占用，所以 OpenClipboard 重试几次；失败静默降级，
 * 不把错误抛回仓颉侧（复制失败不应打断界面操作）。 */
static void write_clipboard_utf8(const char* utf8)
{
    int tries = 0;
    while (!OpenClipboard(g_app.hwnd)) {
        if (++tries > 5) return;
        Sleep(10);
    }
    EmptyClipboard();
    if (utf8 && utf8[0]) {
        int n = MultiByteToWideChar(CP_UTF8, 0, utf8, -1, NULL, 0);
        if (n > 0) {
            HGLOBAL h = GlobalAlloc(GMEM_MOVEABLE, (SIZE_T)n * sizeof(wchar_t));
            if (h) {
                wchar_t* p = (wchar_t*)GlobalLock(h);
                if (p && MultiByteToWideChar(CP_UTF8, 0, utf8, -1, p, n) == n) {
                    GlobalUnlock(h);
                    SetClipboardData(CF_UNICODETEXT, h);
                } else {
                    GlobalUnlock(h);
                    GlobalFree(h);
                }
            }
        }
    }
    CloseClipboard();
}

static int queue_push(cw_app* a, const cw_event* ev)
{
    if (!ev || ev->size < (uint32_t)sizeof(cw_event)) return CW_ERR_INVALID;
    if (ev->kind != CW_EV_QUIT && (ev->kind < 1 || ev->kind > 31)) return CW_ERR_INVALID;
    EnterCriticalSection(&a->cs);
    if (((a->tail + 1) % CW_QUEUE_SIZE) == a->head) {
        LeaveCriticalSection(&a->cs);
        return CW_ERR_QUEUE_FULL;
    }
    a->queue[a->tail] = *ev;
    a->tail = (a->tail + 1) % CW_QUEUE_SIZE;
    LeaveCriticalSection(&a->cs);
    return CW_OK;
}

static void wake_ui(cw_app* a)
{
    if (a->hwnd) PostMessageW(a->hwnd, CW_MSG_WAKE, 0, 0);
}

static void emit(cw_app* a, uint32_t kind, int32_t p1, int32_t p2, int32_t p3, int32_t p4,
                 float fx, float fy, uint32_t flags)
{
    cw_event e;
    memset(&e, 0, sizeof(e));
    e.size = (uint32_t)sizeof(e);
    e.kind = kind;
    e.ts_ns = (uint64_t)now_ns();
    e.window = (uint64_t)(uintptr_t)&g_app;
    e.a = p1; e.b = p2; e.c = p3; e.d = p4;
    e.fx = fx; e.fy = fy; e.flags = flags;
    if (queue_push(a, &e) == CW_OK) wake_ui(a);
}

static uint32_t mod_bits(void)
{
    uint32_t m = 0;
    if (GetKeyState(VK_SHIFT) & 0x8000)   m |= CW_MOD_SHIFT;
    if (GetKeyState(VK_CONTROL) & 0x8000) m |= CW_MOD_CONTROL;
    if (GetKeyState(VK_MENU) & 0x8000)    m |= CW_MOD_ALT;
    return m;
}

static void emit_key(cw_app* a, int vk, int down)
{
    emit(a, down ? CW_EV_KEY : CW_EV_KEY_UP, vk, GetKeyState(VK_SHIFT), GetKeyState(VK_CONTROL),
         GetKeyState(VK_MENU), 0.0f, 0.0f, mod_bits());
}

/* UTF-16 → 码点；孤立代理对直接丢弃，避免把无效码点交给上层 */
static void emit_utf16(cw_app* a, UINT ch)
{
    uint32_t cp;
    if (ch >= 0xD800 && ch <= 0xDBFF) {
        if (g_pending_hi < 0) { g_pending_hi = (int)ch; return; }
        return; /* 连续高位，丢弃旧的 */
    } else if (ch >= 0xDC00 && ch <= 0xDFFF) {
        if (g_pending_hi < 0) return; /* 孤立低位，丢弃 */
        cp = ((uint32_t)(g_pending_hi - 0xD800) << 10) + (uint32_t)(ch - 0xDC00) + 0x10000u;
        g_pending_hi = -1;
    } else {
        if (g_pending_hi >= 0) { g_pending_hi = -1; return; } /* 高位后不是低位，丢弃 */
        cp = (uint32_t)ch;
    }
    emit(a, CW_EV_TEXT, (int32_t)cp, 0, 0, 0, 0.0f, 0.0f, mod_bits());
}

/* 汇报客户区尺寸（物理像素）+ 逻辑尺寸，供仓颉侧记录/布局使用 */
static void emit_resize(cw_app* a, int w, int h)
{
    if (w <= 0 || h <= 0) return;
    emit(a, CW_EV_WINDOW_RESIZE, w, h, w, h, (float)w / a->scale, (float)h / a->scale, 0);
}

/* 鼠标移动：带按键位（拖拽），并把 8ms 内的多次移动合并成最后一次 */
static void emit_move(cw_app* a, int x, int y)
{
    uint32_t flags = 0;
    if (getenv("CW_DEBUG_INPUT") != NULL) {
        fprintf(stdout, "[move] %d,%d\n", x, y);
        fflush(stdout);
    }
    if (GetKeyState(VK_LBUTTON) & 0x8000) flags |= CW_BTN_LEFT;
    if (GetKeyState(VK_RBUTTON) & 0x8000) flags |= CW_BTN_RIGHT;
    if (GetKeyState(VK_MBUTTON) & 0x8000) flags |= CW_BTN_MIDDLE;
    emit(a, CW_EV_POINTER_MOVE, x, y, 0, 0, (float)x / a->scale, (float)y / a->scale, flags);
}

/* 把 8ms 合并窗口内最后一次移动补发出去（按键/滚轮/呈现/关闭前调用） */
static void flush_pending_move(cw_app* a)
{
    if (!a->pending_move) return;
    a->pending_move = 0;
    a->last_move_ms = GetTickCount64();
    emit_move(a, a->pm_x, a->pm_y);
}

static void emit_pointer_button(cw_app* a, int down, UINT msg, LPARAM lp)
{
    uint32_t btn = CW_BTN_LEFT;
    if (msg == WM_RBUTTONDOWN || msg == WM_RBUTTONUP) btn = CW_BTN_RIGHT;
    if (msg == WM_MBUTTONDOWN || msg == WM_MBUTTONUP) btn = CW_BTN_MIDDLE;
    int x = GET_X_LPARAM(lp), y = GET_Y_LPARAM(lp);
    emit(a, down ? CW_EV_POINTER_BUTTON : CW_EV_POINTER_BUTTON_UP,
         x, y, (int32_t)btn, 0, (float)x / a->scale, (float)y / a->scale, btn);
}

static void drain_commands(cw_app* a)
{
    uint32_t cmd = 0;
    int64_t arg = 0;
    EnterCriticalSection(&a->cs);
    if (a->pending_cmd) {
        cmd = a->pending_cmd;
        arg = a->pending_arg;
        a->pending_cmd = 0;
        a->pending_arg = 0;
    }
    LeaveCriticalSection(&a->cs);
    if (!cmd) return;

    switch (cmd) {
    case CW_CMD_SET_TITLE: {
        wchar_t w[128];
        const char* p = (const char*)(uintptr_t)arg;
        if (p && to_wide(p, w, 128) && a->hwnd) SetWindowTextW(a->hwnd, w);
        break;
    }
    case CW_CMD_INVALIDATE:
        /* 重绘请求由仓颉侧 cw_app_post(CW_EV_REDRAW) 投递；此命令保留为兼容空操作 */
        break;
    case CW_CMD_CLOSE:
        if (a->hwnd) PostMessageW(a->hwnd, WM_CLOSE, 0, 0);
        break;
    case CW_CMD_SET_CURSOR:
        if (a->hwnd) SetCursor(LoadCursorW(NULL, arg == 1 ? IDC_HAND : IDC_ARROW));
        break;
    case CW_CMD_CLIPBOARD_SET: {
        const char* s = (const char*)(uintptr_t)arg;
        if (s) write_clipboard_utf8(s);
        break;
    }
    case CW_CMD_IME_PREEDIT:
        /* Win32 的组合输入由系统输入法窗口负责（WM_IME_*），不需要界面内联预编辑：
         * 这里接受命令以保持 ABI 一致，开或关都不改变行为。 */
        break;
    default:
        break;
    }
}

static void drain(cw_app* a)
{
    drain_commands(a);
    int budget = 64;
    while (budget-- > 0) {
        cw_event ev;
        int have = 0;
        EnterCriticalSection(&a->cs);
        if (a->head != a->tail) {
            ev = a->queue[a->head];
            a->head = (a->head + 1) % CW_QUEUE_SIZE;
            have = 1;
        }
        LeaveCriticalSection(&a->cs);
        if (!have) return;
        if (a->cb) a->cb((uint64_t)(uintptr_t)&g_app, &ev);
    }
    wake_ui(a);
}

static void render_placeholder(HWND h)
{
    PAINTSTRUCT ps;
    HDC dc = BeginPaint(h, &ps);
    HBRUSH b = CreateSolidBrush(RGB(36, 38, 50));
    FillRect(dc, &ps.rcPaint, b);
    DeleteObject(b);

    RECT rc;
    GetClientRect(h, &rc);
    wchar_t wbuf[128];
    StringCchPrintfW(wbuf, 128, L"苍梧 (Cangwu) MVP  |  C ABI v%u", CW_ABI_VERSION);
    SetBkMode(dc, TRANSPARENT);
    SetTextColor(dc, RGB(225, 230, 240));
    DrawTextW(dc, wbuf, -1, &rc, DT_CENTER | DT_VCENTER | DT_SINGLELINE);
    EndPaint(h, &ps);
}

/* ---- 可选 UIA 桥（cw_uia.dll 存在则启用，缺失静默降级） ---- */
typedef void (CW_CALL *cw_uia_begin_fn)(void);
typedef void (CW_CALL *cw_uia_node_fn)(int32_t, int32_t, int32_t, int32_t, int32_t, const char*, int32_t);
typedef void (CW_CALL *cw_uia_node2_fn)(int32_t, int32_t, int32_t, int32_t, int32_t, const char*, const char*, int32_t);
typedef void (CW_CALL *cw_uia_end_fn)(void);
typedef LRESULT (CW_CALL *cw_uia_getobj_fn)(HWND, WPARAM, LPARAM);
static HMODULE         g_uia;
static cw_uia_begin_fn g_uia_begin;
static cw_uia_node_fn  g_uia_node;
static cw_uia_node2_fn g_uia_node2;
static cw_uia_end_fn   g_uia_end;
static cw_uia_getobj_fn g_uia_getobj;
typedef void (CW_CALL *cw_uia_center_fn)(int32_t, int32_t*, int32_t*);
static cw_uia_center_fn g_uia_center;

static void uia_load(void)
{
    if (g_uia) return;
    g_uia = LoadLibraryW(L"cw_uia.dll");
    if (g_uia) {
        g_uia_begin  = (cw_uia_begin_fn)GetProcAddress(g_uia, "cw_uia_publish_begin");
        g_uia_node   = (cw_uia_node_fn)GetProcAddress(g_uia, "cw_uia_publish_node");
        g_uia_node2  = (cw_uia_node2_fn)GetProcAddress(g_uia, "cw_uia_publish_node2");
        g_uia_end    = (cw_uia_end_fn)GetProcAddress(g_uia, "cw_uia_publish_end");
        g_uia_getobj = (cw_uia_getobj_fn)GetProcAddress(g_uia, "cw_uia_handle_getobject");
        g_uia_center = (cw_uia_center_fn)GetProcAddress(g_uia, "cw_uia_node_center");
    }
}

CW_API void CW_CALL cw_uia_publish_begin(void) { uia_load(); if (g_uia_begin) g_uia_begin(); }
CW_API void CW_CALL cw_uia_publish_node(int32_t kind, int32_t x, int32_t y,
                                        int32_t width, int32_t height, const char* name,
                                        int32_t state)
{
    uia_load();
    if (g_uia_node) g_uia_node(kind, x, y, width, height, name, state);
}
CW_API void CW_CALL cw_uia_publish_node2(int32_t kind, int32_t x, int32_t y,
                                         int32_t width, int32_t height, const char* name,
                                         const char* value, int32_t state)
{
    uia_load();
    /* 旧版 cw_uia.dll 没有 node2：把值拼回名称，保证值仍然可见 */
    if (g_uia_node2) {
        g_uia_node2(kind, x, y, width, height, name, value, state);
    } else if (g_uia_node) {
        char buf[512];
        if (value && *value) {
            snprintf(buf, sizeof(buf), "%s: %s", name ? name : "", value);
            g_uia_node(kind, x, y, width, height, buf, state);
        } else {
            g_uia_node(kind, x, y, width, height, name, state);
        }
    }
}
CW_API void CW_CALL cw_uia_publish_end(void) { uia_load(); if (g_uia_end) g_uia_end(); }

static LRESULT CALLBACK wnd_proc(HWND h, UINT msg, WPARAM wp, LPARAM lp)
{
    cw_app* a = &g_app;

    switch (msg) {
    case WM_GETOBJECT:
        uia_load();
        if (g_uia_getobj) {
            LRESULT r = g_uia_getobj(h, wp, lp);
            if (r) return r;
        }
        return DefWindowProcW(h, msg, wp, lp);
    case WM_NCCREATE: {
        CREATESTRUCTW* cs = (CREATESTRUCTW*)lp;
        a->hwnd = h;
        SetWindowLongPtrW(h, GWLP_USERDATA, (LONG_PTR)cs->lpCreateParams);
        /* 必须转交 DefWindowProcW：直接 return TRUE 会导致 CreateWindowExW 不设置窗口标题 */
        return DefWindowProcW(h, msg, wp, lp);
    }
    case WM_SIZE:
        if (wp != SIZE_MINIMIZED) {
            int w = LOWORD(lp), hh = HIWORD(lp);
            if (w > 0 && hh > 0) {
                g_render->resize(w, hh);
                emit_resize(a, w, hh);
            }
        }
        return 0;
    case WM_GETMINMAXINFO: {
        /* 最小客户区 320x240 DIP：拖到极小尺寸时布局会算出 0 宽，仓颉侧 acquireFrame
         * 还会白等 40 次重试；这里直接让窗口管理器限制下限。 */
        MINMAXINFO* mmi = (MINMAXINFO*)lp;
        int minw = (int)(320.0f * (a->scale > 0.0f ? a->scale : 1.0f));
        int minh = (int)(240.0f * (a->scale > 0.0f ? a->scale : 1.0f));
        RECT r;
        r.left = 0;
        r.top = 0;
        r.right = minw;
        r.bottom = minh;
        AdjustWindowRectEx(&r, (DWORD)GetWindowLongPtrW(h, GWL_STYLE), FALSE, 0);
        mmi->ptMinTrackSize.x = r.right - r.left;
        mmi->ptMinTrackSize.y = r.bottom - r.top;
        return 0;
    }
    case WM_DPICHANGED: {
        UINT dpi = HIWORD(wp);
        a->scale = (float)dpi / 96.0f;
        RECT* r = (RECT*)lp;
        if (r) SetWindowPos(h, NULL, r->left, r->top, r->right - r->left, r->bottom - r->top,
                            SWP_NOZORDER | SWP_NOACTIVATE);
        RECT cr;
        GetClientRect(h, &cr);
        g_render->resize(cr.right, cr.bottom);
        emit(a, CW_EV_DPI, (int32_t)dpi, (int32_t)(a->scale * 100.0f), 0, 0,
             a->scale, a->scale, 0);
        return 0;
    }
    case WM_CLOSE:
        emit(a, CW_EV_WINDOW_CLOSE, 0, 0, 0, 0, 0.0f, 0.0f, 0);
        DestroyWindow(h);
        return 0;
    case WM_DESTROY:
        EnterCriticalSection(&a->cs);
        a->quit = 1;
        LeaveCriticalSection(&a->cs);
        WakeAllConditionVariable(&a->cv);
        PostQuitMessage(0);
        return 0;
    case WM_ERASEBKGND:
        return 1;   /* 槽渲染会覆盖全客户区；首帧占位由 WM_PAINT 负责 */
    case WM_PAINT:
        if (!g_app.presented) {
            render_placeholder(h);
        } else {
            PAINTSTRUCT ps;
            BeginPaint(h, &ps);
            EndPaint(h, &ps);
        }
        return 0;
    case WM_LBUTTONDOWN: flush_pending_move(a); emit_pointer_button(a, 1, msg, lp); return 0;
    case WM_LBUTTONUP:   emit_pointer_button(a, 0, msg, lp); return 0;
    case WM_RBUTTONDOWN: flush_pending_move(a); emit_pointer_button(a, 1, msg, lp); return 0;
    case WM_RBUTTONUP:   emit_pointer_button(a, 0, msg, lp); return 0;
    case WM_MBUTTONDOWN: flush_pending_move(a); emit_pointer_button(a, 1, msg, lp); return 0;
    case WM_MBUTTONUP:   emit_pointer_button(a, 0, msg, lp); return 0;
    case WM_MOUSEMOVE: {
        int x = GET_X_LPARAM(lp), y = GET_Y_LPARAM(lp);
        a->pending_move = 0;
        a->last_move_ms = GetTickCount64();
        emit_move(a, x, y);   /* MVP：逐条转发，合并由上层按需做 */
        return 0;
    }
    case WM_MOUSEWHEEL: {
        POINT pt = { GET_X_LPARAM(lp), GET_Y_LPARAM(lp) };
        ScreenToClient(h, &pt);
        flush_pending_move(a);
        emit(a, CW_EV_POINTER_WHEEL, pt.x, pt.y, GET_WHEEL_DELTA_WPARAM(wp) / WHEEL_DELTA, 0, (float)pt.x / a->scale, (float)pt.y / a->scale, 0);
        return 0;
    }
    case WM_KEYDOWN: case WM_SYSKEYDOWN: emit_key(a, (int)wp, 1); return 0;
    case WM_KEYUP:   case WM_SYSKEYUP:   emit_key(a, (int)wp, 0); return 0;
    case WM_CHAR:
        if (a->ime_char_skip > 0) {
            a->ime_char_skip--;
            return 0;
        }
        if (wp == 8 || wp >= 32) emit_utf16(a, (UINT)wp);
        return 0;
    case WM_IME_COMPOSITION:
        if (a->hwnd == h && (lp & GCS_COMPSTR)) {
            HIMC imc2 = ImmGetContext(h);
            if (imc2) {
                LONG n2 = ImmGetCompositionStringW(imc2, GCS_COMPSTR, NULL, 0);
                if (n2 > 0 && (size_t)n2 < 2048) {
                    WCHAR pbuf[1024];
                    LONG m2 = ImmGetCompositionStringW(imc2, GCS_COMPSTR, pbuf, (DWORD)sizeof(pbuf));
                    /* 先发一条 a=-1 复位，避免把每轮增量 COMPSTR 叠加成重复串 */
                    if (m2 >= 0) {
                        emit(a, CW_EV_IME_PREEDIT, -1, 0, 0, 0, 0, 0, 0);
                    }
                    if (m2 > 0) {
                        int cnt2 = (int)(m2 / sizeof(WCHAR));
                        for (int i = 0; i < cnt2; ++i) {
                            emit(a, CW_EV_IME_PREEDIT, (uint32_t)pbuf[i], 0, 0, 0, 0, 0, 0);
                        }
                    }
                }
                ImmReleaseContext(h, imc2);
            }
        }
        if (a->hwnd == h && (lp & GCS_RESULTSTR)) {
            HIMC imc = ImmGetContext(h);
            if (imc) {
                LONG n = ImmGetCompositionStringW(imc, GCS_RESULTSTR, NULL, 0);
                if (n >= 0 && (size_t)n < 1024) {
                    WCHAR buf[1024];
                    LONG m = ImmGetCompositionStringW(imc, GCS_RESULTSTR, buf, (DWORD)sizeof(buf));
                    if (m > 0) {
                        int cnt = (int)(m / sizeof(WCHAR));
                        for (int i = 0; i < cnt; ++i) emit_utf16(a, (UINT)buf[i]);
                        /* 部分输入法在上屏后还会补发 WM_CHAR，跳过等量字符避免重复 */
                        a->ime_char_skip += cnt;
                    }
                }
                ImmReleaseContext(h, imc);
            }
            DefWindowProcW(h, msg, wp, lp);
        }
        return 0;
    case CW_MSG_UIA: {
        if (g_uia_center) {
            int32_t dx = 0, dy = 0;
            g_uia_center((int32_t)wp, &dx, &dy);
            float s = a->scale > 0 ? a->scale : 1.0f;
            int32_t px = (int32_t)(dx * s + 0.5f);
            int32_t py = (int32_t)(dy * s + 0.5f);
            LPARAM lp2 = ((LPARAM)(py & 0xFFFF) << 16) | (LPARAM)(px & 0xFFFF);
            flush_pending_move(a);
            emit_pointer_button(a, 1, WM_LBUTTONDOWN, lp2);
            emit_pointer_button(a, 0, WM_LBUTTONUP, lp2);
        }
        return 0;
    }
    case CW_MSG_WAKE:
        drain(a);
        return 0;
    case CW_MSG_PRESENT:
        if (a->quit) return 0;
        flush_pending_move(a);
        if (a->hwnd) {
            int dropped = cw_render_dropped_frames();
            g_render->present((void*)a->hwnd);
            g_app.presented = 1;
            /* 后端因几何不符丢了帧：窗口上留着旧画面，补发一次 resize 事件
             * 让上层按当前尺寸整帧重画（ui.cj 的 onResize 会置 fullDirty）。 */
            if (cw_render_dropped_frames() != dropped) {
                RECT cr;
                GetClientRect(a->hwnd, &cr);
                emit_resize(a, (int)(cr.right - cr.left), (int)(cr.bottom - cr.top));
            }
        }
        return 0;

    default:
        return DefWindowProcW(h, msg, wp, lp);
    }
}

static DWORD WINAPI ui_thread(LPVOID arg)
{
    cw_app* a = (cw_app*)arg;
    HINSTANCE inst = GetModuleHandleW(NULL);

    WNDCLASSEXW wc;
    memset(&wc, 0, sizeof(wc));
    wc.cbSize = sizeof(wc);
    wc.style = CS_HREDRAW | CS_VREDRAW;
    wc.lpfnWndProc = wnd_proc;
    wc.hInstance = inst;
    wc.hCursor = LoadCursorW(NULL, IDC_ARROW);
    wc.lpszClassName = CW_WNDCLASS;
    if (!RegisterClassExW(&wc)) {
        set_error("RegisterClassExW failed");
        a->create_ok = 0;
        SetEvent(a->ready);
        return 1;
    }

    {
        const char* be = getenv("CW_BACKEND");
        if (be && _stricmp(be, "skia") == 0) g_render = &cw_render_skia;
    }
    DWORD style = WS_OVERLAPPEDWINDOW;
    DWORD exstyle = WS_EX_APPWINDOW;
    if (!a->resizable) style = WS_OVERLAPPED | WS_CAPTION | WS_SYSMENU | WS_MINIMIZEBOX;

    UINT dpi = GetDpiForSystem();
    float initScale = (float)dpi / 96.0f;
    RECT rc = { 0, 0, (LONG)((float)a->w0 * initScale + 0.5f),
                (LONG)((float)a->h0 * initScale + 0.5f) };
    FARPROC adj = GetProcAddress(GetModuleHandleW(L"user32.dll"), "AdjustWindowRectExForDpi");
    if (adj) {
        typedef BOOL (WINAPI *fn_adj)(LPRECT, DWORD, BOOL, DWORD, UINT);
        ((fn_adj)adj)(&rc, style, FALSE, exstyle, dpi);
    } else {
        AdjustWindowRectEx(&rc, style, FALSE, exstyle);
    }

    HWND h = CreateWindowExW(exstyle, CW_WNDCLASS, a->title[0] ? a->title : L"苍梧",
                             style | WS_CLIPCHILDREN,
                             CW_USEDEFAULT, CW_USEDEFAULT,
                             rc.right - rc.left, rc.bottom - rc.top,
                             NULL, NULL, inst, (LPVOID)a);
    if (!h) {
        set_error("CreateWindowExW failed");
        a->create_ok = 0;
        SetEvent(a->ready);
        return 1;
    }
    a->hwnd = h;
    a->scale = dpi_scale(h);

    RECT cr;
    GetClientRect(h, &cr);
    a->presented = 0;
    int bk_rc = g_render->init((void*)h, (int32_t)cr.right, (int32_t)cr.bottom);
    if (bk_rc != CW_OK && g_render != &cw_render_cpu) {
        fprintf(stderr, "[cangwu] backend=%s init failed (rc=%d), fallback to cpu\n", g_render->name, bk_rc);
        g_render = &cw_render_cpu;
        g_render->init((void*)h, (int32_t)cr.right, (int32_t)cr.bottom);
    }
    a->create_ok = 1;
    SetEvent(a->ready);

    ShowWindow(h, SW_SHOW);
    UpdateWindow(h);

    MSG msg;
    int running = 1;
    while (running) {
        EnterCriticalSection(&a->cs);
        int quit = a->quit;
        LeaveCriticalSection(&a->cs);
        if (quit) break;

        BOOL r = GetMessageW(&msg, NULL, 0, 0);
        if (r == 0 || r == -1) break;
        TranslateMessage(&msg);
        DispatchMessageW(&msg);
    }

    EnterCriticalSection(&a->cs);
    a->quit = 1;
    a->exit_code = CW_OK;
    LeaveCriticalSection(&a->cs);
    WakeAllConditionVariable(&a->cv);
    return 0;
}

CW_API uint32_t CW_CALL cw_abi_version(void) { return CW_ABI_VERSION; }

CW_API cw_status CW_CALL cw_app_create(const cw_window_desc* d, cw_event_fn cb, uint64_t* out_app)
{
    if (!d || !out_app) return CW_ERR_INVALID;
    if (d->size < (uint32_t)sizeof(cw_window_desc) || d->abi_version != CW_ABI_VERSION) return CW_ERR_INVALID;
    if (!d->title_utf8 || d->width <= 0 || d->height <= 0) return CW_ERR_INVALID;

    if (g_app.state == ST_CREATING || g_app.state == ST_RUNNING || g_app.state == ST_CLOSING) return CW_ERR_BUSY;

    memset(&g_app, 0, sizeof(g_app));
    g_app.state = ST_CREATING;
    g_app.cb = cb;
    g_app.w0 = d->width;
    g_app.h0 = d->height;
    g_app.resizable = d->resizable ? 1 : 0;
    if (!to_wide(d->title_utf8, g_app.title, 128)) return CW_ERR_INVALID;
    g_app.scale = 1.0f;

    InitializeCriticalSection(&g_app.cs);
    InitializeConditionVariable(&g_app.cv);
    g_app.ready = CreateEventW(NULL, TRUE, FALSE, NULL);
    if (!g_app.ready) {
        DeleteCriticalSection(&g_app.cs);
        g_app.state = ST_CLOSED;
        return CW_ERR_NOMEM;
    }

    dpi_aware();

    g_app.thread = CreateThread(NULL, 0, ui_thread, &g_app, 0, &g_app.thread_id);
    if (!g_app.thread) {
        CloseHandle(g_app.ready);
        DeleteCriticalSection(&g_app.cs);
        g_app.state = ST_CLOSED;
        return CW_ERR_NOMEM;
    }

    DWORD w = WaitForSingleObject(g_app.ready, 10000);
    if (w != WAIT_OBJECT_0) {
        if (g_app.hwnd) PostMessageW(g_app.hwnd, WM_CLOSE, 0, 0);
        WaitForSingleObject(g_app.thread, 2000);
        CloseHandle(g_app.thread);
        CloseHandle(g_app.ready);
        DeleteCriticalSection(&g_app.cs);
        g_app.thread = NULL;
        g_app.ready = NULL;
        g_app.hwnd = NULL;
        g_app.state = ST_CLOSED;
        return CW_ERR_TIMEOUT;
    }
    CloseHandle(g_app.ready);
    g_app.ready = NULL;
    if (getenv("CW_IME_TEST") != NULL) {
        /* 诊断注入：验证 CW_EV_IME_PREEDIT 的 C→仓颉链路（真实 IME 事件仍由 WM_IME_COMPOSITION 生成） */
        emit(&g_app, CW_EV_IME_PREEDIT, -1, 0, 0, 0, 0, 0, 0);
        emit(&g_app, CW_EV_IME_PREEDIT, 0x7A, 0, 0, 0, 0, 0, 0);
        emit(&g_app, CW_EV_IME_PREEDIT, 0x68, 0, 0, 0, 0, 0, 0);
    }

    if (!g_app.create_ok) {
        WaitForSingleObject(g_app.thread, 2000);
        CloseHandle(g_app.thread);
        g_app.thread = NULL;
        DeleteCriticalSection(&g_app.cs);
        g_app.hwnd = NULL;
        g_app.state = ST_CLOSED;
        return CW_ERR_PLATFORM;
    }

    g_app.state = ST_RUNNING;
    *out_app = (uint64_t)(uintptr_t)&g_app;
    return CW_OK;
}

CW_API cw_status CW_CALL cw_app_run(uint64_t app, int32_t* out_exit)
{
    CW_CLOSED_GUARD();
    cw_app* a = cw_lookup(app);
    if (!a) return CW_ERR_CLOSED;
    if (out_exit) *out_exit = 0;

    for (;;) {
        EnterCriticalSection(&a->cs);
        int quit = a->quit;
        cw_status code = a->exit_code;
        LeaveCriticalSection(&a->cs);
        if (quit) {
            if (out_exit) *out_exit = (int32_t)code;
            return CW_OK;
        }
        Sleep(4);   /* 非回调线程轮询 quit；事件回调仍只在 C UI 线程 */
    }
}

CW_API cw_status CW_CALL cw_app_post(uint64_t app, const cw_event* ev)
{
    CW_CLOSED_GUARD();
    cw_app* a = cw_lookup(app);
    if (!a) return CW_ERR_CLOSED;
    int st = queue_push(a, ev);
    if (st == CW_OK) wake_ui(a);
    return (cw_status)st;
}

CW_API cw_status CW_CALL cw_app_post_cmd(uint64_t app, uint32_t cmd, int64_t arg)
{
    CW_CLOSED_GUARD();
    cw_app* a = cw_lookup(app);
    if (!a) return CW_ERR_CLOSED;
    if (cmd < CW_CMD_SET_TITLE || cmd > CW_CMD_IME_PREEDIT) return CW_ERR_INVALID;
    EnterCriticalSection(&a->cs);
    if (a->pending_cmd) {
        LeaveCriticalSection(&a->cs);
        return CW_ERR_QUEUE_FULL;
    }
    a->pending_cmd = cmd;
    a->pending_arg = arg;
    LeaveCriticalSection(&a->cs);
    wake_ui(a);
    return CW_OK;
}

CW_API cw_status CW_CALL cw_frame_acquire(uint64_t app, cw_frame_desc* out)
{
    CW_CLOSED_GUARD();
    cw_app* a = cw_lookup(app);
    if (!a || !out) return CW_ERR_INVALID;
    if (!g_render || !g_render->acquire) return CW_ERR_UNSUPPORTED;
    if (out->size < (uint32_t)sizeof(cw_frame_desc)) return CW_ERR_INVALID;
    cw_status st = (cw_status)g_render->acquire(out);
    if (st == CW_OK && out->format != CW_FMT_BGRA8) {
        g_render->release(out->slot);
        return CW_ERR_INVALID;
    }
    return st;
}

CW_API cw_status CW_CALL cw_frame_submit_rect(uint64_t app, uint32_t slot, int32_t dx, int32_t dy, int32_t dw, int32_t dh)
{
    cw_app* a = cw_lookup(app);
    if (!a) return CW_ERR_CLOSED;
    if (a->state < ST_RUNNING) return CW_ERR_INVALID;
    if (!g_render) return CW_ERR_UNSUPPORTED;
    cw_status st = g_render->submit_rect
        ? (cw_status)g_render->submit_rect(slot, dx, dy, dw, dh)
        : (cw_status)g_render->submit(slot);
    if (st == CW_OK && a->hwnd) PostMessageW(a->hwnd, CW_MSG_PRESENT, 0, 0);
    return st;
}

CW_API cw_status CW_CALL cw_frame_submit(uint64_t app, uint32_t slot)
{
    CW_CLOSED_GUARD();
    cw_app* a = cw_lookup(app);
    if (!a || !g_render) return CW_ERR_CLOSED;
    cw_status st = (cw_status)g_render->submit(slot);
    if (st == CW_OK && a->hwnd) PostMessageW(a->hwnd, CW_MSG_PRESENT, 0, 0);
    return st;
}

CW_API cw_status CW_CALL cw_frame_release(uint64_t app, uint32_t slot)
{
    CW_CLOSED_GUARD();
    if (!cw_lookup(app) || !g_render) return CW_ERR_CLOSED;
    return (cw_status)g_render->release(slot);
}

CW_API cw_status CW_CALL cw_frame_fill_rect(uint64_t app, uint32_t slot, int32_t x, int32_t y, int32_t w, int32_t h, uint32_t color)
{
    CW_CLOSED_GUARD();
    if (!cw_lookup(app) || !g_render || !g_render->fill_rect) return CW_ERR_CLOSED;
    return (cw_status)g_render->fill_rect(slot, x, y, w, h, color);
}
static HFONT g_measure_font = NULL;
static int32_t g_measure_px = 0;

CW_API int32_t CW_CALL cw_measure_text(const char* utf8, int32_t px)
{
    if (!utf8 || px <= 0) return 0;
    int n = MultiByteToWideChar(CP_UTF8, 0, utf8, -1, NULL, 0);
    if (n <= 1) return 0;
    if (n > 2048) n = 2048;
    static wchar_t buf[2048];
    MultiByteToWideChar(CP_UTF8, 0, utf8, -1, buf, n);
    if (g_measure_px != px || !g_measure_font) {
        if (g_measure_font) DeleteObject(g_measure_font);
        g_measure_font = CreateFontW(-px, 0, 0, 0, FW_NORMAL, FALSE, FALSE, FALSE,
                                     DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS,
                                     CLEARTYPE_QUALITY, DEFAULT_PITCH, L"Microsoft YaHei");
        g_measure_px = px;
    }
    HDC dc = GetDC(NULL);
    if (!dc) return 0;
    HGDIOBJ old = SelectObject(dc, g_measure_font);
    SIZE sz = { 0, 0 };
    GetTextExtentPoint32W(dc, buf, n - 1, &sz);
    SelectObject(dc, old);
    ReleaseDC(NULL, dc);
    return (int32_t)sz.cx;
}

CW_API cw_status CW_CALL cw_frame_clip(uint64_t app, uint32_t slot,
                                       int32_t x, int32_t y, int32_t w, int32_t h)
{
    CW_CLOSED_GUARD();
    if (!cw_lookup(app)) return CW_ERR_CLOSED;
    cw_render_cpu_clip(slot, x, y, w, h);
    return CW_OK;
}

CW_API cw_status CW_CALL cw_frame_text(uint64_t app, uint32_t slot,
                                       int32_t x, int32_t y, int32_t px,
                                       const char* utf8, uint32_t color)
{
    if (!cw_lookup(app) || !g_render || !g_render->text) return CW_ERR_CLOSED;
    return (cw_status)g_render->text(slot, x, y, px, utf8, color);
}

CW_API cw_status CW_CALL cw_display_scale(uint64_t app, float* out_scale)
{
    CW_CLOSED_GUARD();
    cw_app* a = cw_lookup(app);
    if (!a || !out_scale) return CW_ERR_CLOSED;
    *out_scale = a->scale > 0.0f ? a->scale : 1.0f;
    return CW_OK;
}

CW_API cw_status CW_CALL cw_clipboard_get(char* buf, size_t cap, size_t* out_len)
{
    CW_CLOSED_GUARD();
    cw_app* a = cw_lookup((uint64_t)(uintptr_t)&g_app);
    if (!a || !out_len) return CW_ERR_INVALID;
    *out_len = 0;
    if (!a->hwnd) return CW_ERR_PLATFORM;

    if (!OpenClipboard(a->hwnd)) { set_error("OpenClipboard failed"); return CW_ERR_PLATFORM; }
    HANDLE h = GetClipboardData(CF_UNICODETEXT);
    if (!h) {
        /* 空剪贴板：与 X11 侧语义对齐（CW_OK + 长度 0），不当作平台错误 */
        CloseClipboard();
        return CW_OK;
    }
    LPCWSTR w = (LPCWSTR)GlobalLock(h);
    if (!w) {
        CloseClipboard();
        set_error("GlobalLock failed");
        return CW_ERR_PLATFORM;
    }
    int need = WideCharToMultiByte(CP_UTF8, 0, w, -1, NULL, 0, NULL, NULL);
    if (need <= 0) {
        GlobalUnlock(h);
        CloseClipboard();
        set_error("clipboard conversion failed");
        return CW_ERR_PLATFORM;
    }
    *out_len = (size_t)(need - 1);
    if (!buf || cap == 0) {
        GlobalUnlock(h);
        CloseClipboard();
        return CW_OK;
    }
    if (cap < (size_t)need) {
        GlobalUnlock(h);
        CloseClipboard();
        return CW_ERR_BUFFER;
    }
    WideCharToMultiByte(CP_UTF8, 0, w, -1, buf, (int)cap, NULL, NULL);
    GlobalUnlock(h);
    CloseClipboard();
    return CW_OK;
}

CW_API cw_status CW_CALL cw_clipboard_set(const char* utf8, size_t len)
{
    CW_CLOSED_GUARD();
    char tmp[4096];
    size_t n = utf8 ? strlen(utf8) : 0;
    if (len > 0 && len < n) n = len;          /* 允许写入含 '\0' 前缀的更长缓冲 */
    if (n > sizeof(tmp) - 1) n = sizeof(tmp) - 1;
    if (n > 0) memcpy(tmp, utf8, n);
    tmp[n] = '\0';
    write_clipboard_utf8(tmp);
    return CW_OK;
}

CW_API void CW_CALL cw_app_destroy(uint64_t app)
{
    if (app != (uint64_t)(uintptr_t)&g_app) return;
    if (g_app.state != ST_RUNNING && g_app.state != ST_CLOSING) return;
    if (g_app.thread_id == GetCurrentThreadId()) return;   /* 回调内调用：拒绝（静默，见 §5.7） */

    g_app.state = ST_CLOSING;
    int posted = 0;
    if (g_app.hwnd) posted = (int)PostMessageW(g_app.hwnd, WM_CLOSE, 0, 0);

    if (g_app.thread) {
        DWORD w = WaitForSingleObject(g_app.thread, 5000);
        if (w != WAIT_OBJECT_0 && !posted) {
            PostThreadMessageW(g_app.thread_id, WM_QUIT, 0, 0);
            w = WaitForSingleObject(g_app.thread, 3000);
        }
        if (w == WAIT_OBJECT_0) {
            CloseHandle(g_app.thread);
            g_app.thread = NULL;
        } else {
            /* 超时：线程仍活着。绝不 DeleteCriticalSection / shutdown 后端。 */
            set_error("destroy timeout: UI thread still running");
            return;   /* 保持 ST_CLOSING，后续可重试 destroy */
        }
    }

    if (g_render) g_render->shutdown();
    DeleteCriticalSection(&g_app.cs);
    g_app.cb = NULL;
    g_app.hwnd = NULL;
    g_app.state = ST_CLOSED;
}

CW_API cw_status CW_CALL cw_last_error(char* buf, size_t cap)
{
    if (!buf || cap == 0) return CW_ERR_INVALID;
    StringCchCopyA(buf, cap, g_app.last_error);
    return CW_OK;
}

































