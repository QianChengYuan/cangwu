/* native/src/x11/cw_x11.c —— 苍梧 Linux/X11 平台层
 *
 * 与 native/src/win32/cw_win32.c 同一份 ABI（native/include/cw/abi.h），
 * 语义逐条对齐设计文档 §5.3「平台归一化」与 §4.4「ABI 不变式」：
 *
 *   窗口     XCreateWindow（InputOutput，默认 visual，统一事件掩码）
 *   事件循环 XPending + select(ConnectionNumber)，阻塞上限 ~8ms，兜住 post 唤醒
 *   队列     256 槽环形队列，非 X 线程可安全 post（mutex 保护）
 *   输入     core 事件 + XKB 可检测重复 + XIM（Xutf8LookupString / 预编辑回调）
 *   字体     FreeType（native/src/text/cw_text_ft.c）
 *   剪贴板   CLIPBOARD（回退 PRIMARY）selection，UTF8_STRING
 *   DPI      Xft.dpi（缺省 96 → scale=1.0），仅用于逻辑像素换算
 *   渲染     Window + XImage 帧槽（native/src/render/cw_render_cpu_x11.c）
 *   生命周期 WM_DELETE_WINDOW → CW_EV_WINDOW_CLOSE → quit
 *
 * 线程模型与 Windows 一致：一个 native UI 线程独占 X 连接；
 * 其他线程只经 post / post_cmd / frame_* / clipboard 请求与队列交互。
 */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdarg.h>
#include <locale.h>
#include <time.h>
#include <errno.h>
#include <pthread.h>
#include <unistd.h>
#include <sys/select.h>

#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <X11/Xatom.h>
#include <X11/Xresource.h>
#include <X11/XKBlib.h>
#include <X11/keysym.h>
#include <X11/extensions/XInput2.h>
#include <X11/extensions/Xrandr.h>
#include <X11/cursorfont.h>

#include "cw/abi.h"
#include "cw_render.h"
#include "cw_x11.h"
#include "cw_text_ft.h"

#define CW_QUEUE_SLOTS 256

#define CW_ST_FREE     0
#define CW_ST_CREATING 1
#define CW_ST_RUNNING  2
#define CW_ST_CLOSING  3
#define CW_ST_CLOSED   4

typedef struct cw_queue {
    cw_event items[CW_QUEUE_SLOTS];
    uint32_t head;   /* 读 */
    uint32_t tail;   /* 写 */
} cw_queue;

typedef struct cw_clip_req {
    int      active;
    char*    buf;
    size_t   cap;
    size_t   need;
    int      done;
    int      result;
} cw_clip_req;

typedef struct cw_app {
    pthread_mutex_t mu;
    pthread_cond_t  ready_cv;
    pthread_cond_t  run_cv;
    pthread_cond_t  clip_cv;

    int      state;
    int      ready;
    cw_status ready_status;
    pthread_t ui_tid;
    int      quit;

    char     title[256];
    int32_t  req_w;
    int32_t  req_h;
    int      resizable;
    cw_event_fn cb;

    char     last_error[256];

    /* X 资源：仅 UI 线程触碰 */
    Display* dpy;
    Window   win;
    Visual*  visual;
    int      screen;
    int      depth;
    cw_x11_surface surf;
    int      xic_ok;           /* XCreateIC 成功 */
    int      im_preedit;       /* 1 = 使用内联预编辑（XIMPreeditCallbacks），0 = 不预编辑（默认） */
    XIM      im;
    XIC      xic;
    XIMCallback preedit_cb;
    XVaNestedList preedit_list;
    Atom     a_wm_delete;
    Atom     a_net_wm_name;
    Atom     a_utf8;
    Atom     a_clipboard;
    Atom     a_prop;
    Atom     a_targets;
    Cursor   cur_arrow;
    Cursor   cur_text;
    Cursor   cur_hand;
    Cursor   cur_cross;
    Cursor   cur_current;
    char     clip_text[4096];  /* 我们作为 selection owner 持有的内容 */

    int32_t  win_w;
    int32_t  win_h;
    double   scale;
    int32_t  dpi;
    int32_t  rr_event_base;   /* RandR 事件基址（0 表示不可用） */
    int      xi_opcode;       /* XInput2 扩展号（0 表示不可用） */
    int      presented;
    int      present_pending;

    const cw_render_backend* backend;

    /* 跨线程：命令槽 + 事件队列 + 剪贴板请求 */
    int      cmd_pending;
    uint32_t cmd;
    int64_t  cmd_arg;
    cw_queue q;
    cw_clip_req clip;
} cw_app;

static cw_app g_app;
static pthread_once_t g_once = PTHREAD_ONCE_INIT;

/* 剪贴板写入的暂存区：cw_clipboard_set 可能来自任意线程（渲染线程/用户线程），
 * 而成为 selection owner 必须由 UI 线程做，所以先存这里再投递
 * CW_CMD_CLIPBOARD_SET(arg=0)，由 drain_commands 设 owner。 */
static pthread_mutex_t g_pending_clip_mu = PTHREAD_MUTEX_INITIALIZER;
static char g_pending_clip[4096];

static void app_once_init(void)
{
    memset(&g_app, 0, sizeof(g_app));
    pthread_mutex_init(&g_app.mu, NULL);
    pthread_cond_init(&g_app.ready_cv, NULL);
    pthread_cond_init(&g_app.run_cv, NULL);
    pthread_cond_init(&g_app.clip_cv, NULL);
    g_app.state = CW_ST_FREE;
    g_app.scale = 1.0;
    g_app.dpi = 96;
}

static uint64_t token_of(cw_app* a) { return (uint64_t)(uintptr_t)a; }

static cw_app* app_from(uint64_t t)
{
    if (t == 0 || t != token_of(&g_app)) return NULL;
    if (g_app.state != CW_ST_RUNNING && g_app.state != CW_ST_CLOSING) return NULL;
    return &g_app;
}

static void set_last_error(cw_app* a, const char* fmt, ...)
{
    if (!a) return;
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(a->last_error, sizeof(a->last_error), fmt, ap);
    va_end(ap);
}

/* 统一「应用不存在/已销毁」的失败文案：每次失败都写一条，
 * 与 Win32 侧 last_error 的用法一致，仓颉侧可以直接把文本报给用户。 */
static cw_status closed_status(void)
{
    set_last_error(&g_app, "cw: app is not running (destroyed or never created)");
    return CW_ERR_CLOSED;
}

static uint64_t now_ns(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}

static uint32_t mods_from_state(unsigned int state)
{
    uint32_t m = 0;
    if (state & ShiftMask)   m |= CW_MOD_SHIFT;
    if (state & ControlMask) m |= CW_MOD_CONTROL;
    if (state & Mod1Mask)    m |= CW_MOD_ALT;
    return m;
}

/* ---------------- 事件队列 ---------------- */

static int q_empty_locked(const cw_app* a)
{
    return a->q.head == a->q.tail;
}

static int q_full_locked(const cw_app* a)
{
    return ((a->q.tail + 1u) % CW_QUEUE_SLOTS) == a->q.head;
}

static int q_push_locked(cw_app* a, const cw_event* ev)
{
    if (q_full_locked(a)) return 0;
    a->q.items[a->q.tail] = *ev;
    a->q.tail = (a->q.tail + 1u) % CW_QUEUE_SLOTS;
    return 1;
}

static int q_pop_locked(cw_app* a, cw_event* out)
{
    if (q_empty_locked(a)) return 0;
    *out = a->q.items[a->q.head];
    a->q.head = (a->q.head + 1u) % CW_QUEUE_SLOTS;
    return 1;
}

/* 只在 UI 线程调用：填公共字段并入队。返回 0 = 队列满（丢弃）。 */
static int emit(cw_app* a, uint32_t kind, int32_t va, int32_t vb, int32_t vc, int32_t vd,
                float fx, float fy, uint32_t flags)
{
    cw_event ev;
    memset(&ev, 0, sizeof(ev));
    ev.size = (uint32_t)sizeof(ev);
    ev.kind = kind;
    ev.ts_ns = now_ns();
    ev.window = token_of(a);
    ev.a = va; ev.b = vb; ev.c = vc; ev.d = vd;
    ev.fx = fx; ev.fy = fy;
    ev.flags = flags;
    pthread_mutex_lock(&a->mu);
    int ok = q_push_locked(a, &ev);
    pthread_mutex_unlock(&a->mu);
    return ok;
}

/* 唤醒 UI 线程（select 最多阻塞 8ms，这里只需打断 XPending 的空转）。 */
static void wake_ui(cw_app* a)
{
    /* 关闭过程中窗口可能已被销毁，向无效窗口投事件会产生 BadWindow，这里直接跳过
     * （Select 的 8ms 超时足以兜住唤醒，唤醒只是优化）。 */
    if (!a->dpy || !a->win || a->quit) return;
    XEvent ev;
    memset(&ev, 0, sizeof(ev));
    ev.xclient.type = ClientMessage;
    ev.xclient.window = a->win;
    ev.xclient.message_type = None;
    ev.xclient.format = 32;
    XSendEvent(a->dpy, a->win, False, NoEventMask, &ev);
    XFlush(a->dpy);
}

/* ---------------- 键盘映射 ---------------- */

/* X11 keysym → Win32 虚拟键码。仓颉侧 ui.cj 直接比较 VK（见设计文档 §5.3 输入归一化），
 * 未归一化的键保持 Win32 惯例：ASCII 字母用大写字母码，数字/标点即 ASCII。 */
static int32_t keysym_to_vk(KeySym ks)
{
    switch (ks) {
    case XK_Return: case XK_KP_Enter: return 13;
    case XK_Tab: case XK_ISO_Left_Tab: return 9;
    case XK_BackSpace: return 8;
    case XK_Escape: return 27;
    case XK_space: return 32;
    case XK_Left: return 37;
    case XK_Up: return 38;
    case XK_Right: return 39;
    case XK_Down: return 40;
    case XK_Home: return 36;
    case XK_End: return 35;
    case XK_Page_Up: return 33;
    case XK_Page_Down: return 34;
    case XK_Insert: return 45;
    case XK_Delete: return 46;
    case XK_Shift_L: case XK_Shift_R: return 16;
    case XK_Control_L: case XK_Control_R: return 17;
    case XK_Alt_L: return 18;
    case XK_Alt_R: case XK_ISO_Level3_Shift: return 165;
    case XK_Super_L: return 91;
    case XK_Super_R: return 92;
    case XK_Menu: return 93;
    case XK_Caps_Lock: return 20;
    case XK_Num_Lock: return 144;
    case XK_Scroll_Lock: return 145;
    case XK_Pause: return 19;
    case XK_Print: return 44;
    case XK_F1: return 112;
    case XK_F2: return 113;
    case XK_F3: return 114;
    case XK_F4: return 115;
    case XK_F5: return 116;
    case XK_F6: return 117;
    case XK_F7: return 118;
    case XK_F8: return 119;
    case XK_F9: return 120;
    case XK_F10: return 121;
    case XK_F11: return 122;
    case XK_F12: return 123;
    case XK_KP_0: return 96;
    case XK_KP_1: return 97;
    case XK_KP_2: return 98;
    case XK_KP_3: return 99;
    case XK_KP_4: return 100;
    case XK_KP_5: return 101;
    case XK_KP_6: return 102;
    case XK_KP_7: return 103;
    case XK_KP_8: return 104;
    case XK_KP_9: return 105;
    case XK_KP_Multiply: return 106;
    case XK_KP_Add: return 107;
    case XK_KP_Subtract: return 109;
    case XK_KP_Decimal: return 110;
    case XK_KP_Divide: return 111;
    default: break;
    }
    if (ks >= XK_a && ks <= XK_z) return (int32_t)(ks - XK_a + 'A');
    if (ks >= 0x20 && ks <= 0x7E) return (int32_t)ks;
    return 0;
}

/* ---------------- DPI / 缩略图 ---------------- */

static double query_scale(Display* dpy)
{
    double scale = 1.0;
    char* rms = XResourceManagerString(dpy);
    if (rms) {
        XrmDatabase db = XrmGetStringDatabase(rms);
        if (db) {
            char* str_name = (char*)"Xft.dpi";
            char* str_class = (char*)"Xft.Dpi";
            XrmValue val;
            char* type = NULL;
            if (XrmGetResource(db, str_name, str_class, &type, &val) && val.addr) {
                double dpi = strtod(val.addr, NULL);
                if (dpi > 48.0 && dpi < 480.0) scale = dpi / 96.0;
            }
            XrmDestroyDatabase(db);
        }
    }
    if (rms == NULL || scale <= 0.0) {
        /* 没有 Xft.dpi 时按 RandR 的显示器物理尺寸估算：取所有显示器里的最大缩放，
         * 多屏混用以最清晰的那块为准，避免高分屏上文字过小。 */
        int nm = 0;
        XRRMonitorInfo* mi = XRRGetMonitors(dpy, DefaultRootWindow(dpy), True, &nm);
        if (mi && nm > 0) {
            double best = 1.0;
            for (int i = 0; i < nm; i++) {
                if (mi[i].width <= 0 || mi[i].height <= 0) continue;
                double mmw = (double)mi[i].mwidth;
                double mmh = (double)mi[i].mheight;
                if (mmw <= 0.0 || mmh <= 0.0) continue;
                double dpi_x = (double)mi[i].width / (mmw / 25.4);
                double dpi_y = (double)mi[i].height / (mmh / 25.4);
                double dpi = dpi_x < dpi_y ? dpi_x : dpi_y;
                double sc = dpi / 96.0;
                if (sc > 0.5 && sc < 6.0 && sc > best) best = sc;
            }
            if (best > 1.0) scale = best;
        }
        if (mi) XRRFreeMonitors(mi);
    }
    if (scale <= 0.0) scale = 1.0;
    return scale;
}

/* 注册 XInput2（触摸序列）与 RandR（多屏 DPI 变化）。
 * 指针仍走 core 事件：同时选 XI2 指针会让同一动作投递两次，这里只接触摸。 */
static void setup_extensions(cw_app* a)
{
    a->rr_event_base = 0;
    a->xi_opcode = 0;
    int ev = 0;
    int err = 0;
    if (XRRQueryExtension(a->dpy, &ev, &err)) {
        a->rr_event_base = ev;
        XRRSelectInput(a->dpy, DefaultRootWindow(a->dpy), RRScreenChangeNotifyMask);
    }
    int major = 2;
    int minor = 2;
    if (XIQueryVersion(a->dpy, &major, &minor) != BadRequest) {
        int op = 0;
        int ev2 = 0;
        int er2 = 0;
        if (XQueryExtension(a->dpy, "XInputExtension", &op, &ev2, &er2)) {
            a->xi_opcode = op;
        }
        unsigned char bits[XIMaskLen(XI_LASTEVENT)];
        memset(bits, 0, sizeof(bits));
        XISetMask(bits, XI_TouchBegin);
        XISetMask(bits, XI_TouchUpdate);
        XISetMask(bits, XI_TouchEnd);
        XIEventMask m;
        m.deviceid = XIAllMasterDevices;
        m.mask_len = (int)sizeof(bits);
        m.mask = bits;
        XISelectEvents(a->dpy, a->win, &m, 1);
    }
    if (getenv("CW_DEBUG_X11")) {
        fprintf(stderr, "[cw-x11] extensions randr=%d xi2=%d scale=%.2f\n",
                (int)a->rr_event_base, a->xi_opcode, a->scale);
    }
}

/* 首帧占位：在仓颉布局接管前先把窗口画成可见内容，便于确认平台层链路打通。 */
static void draw_placeholder(cw_app* a)
{
    cw_frame_desc fd;
    memset(&fd, 0, sizeof(fd));
    if (a->backend->acquire(&fd) != CW_OK || !fd.pixels) return;

    uint8_t* px = (uint8_t*)fd.pixels;
    a->backend->fill_rect(fd.slot, 0, 0, fd.width, fd.height, 0xFFEEF1F5u);    a->backend->fill_rect(fd.slot, 0, 0, fd.width, 44, 0xFF2B6CB0u);

    char line[256];
    int32_t y = 44 + 28;

    a->backend->text(fd.slot, 24, 10, 20, "苍梧 Cangwu", 0xFFFFFFFFu);
    a->backend->text(fd.slot, 24, y, 22, "Linux/X11 平台层已就位", 0xFF1A202Cu);
    y += 40;
    snprintf(line, sizeof(line), "窗口 %dx%d 物理像素 · scale %.2f · slot %u",
             (int)fd.width, (int)fd.height, a->scale, fd.slot);
    a->backend->text(fd.slot, 24, y, 14, line, 0xFF4A5568u);
    y += 28;
    snprintf(line, sizeof(line), "字体后端 FreeType · 后端 %s · ABI v%u",
             a->backend->name, (unsigned)CW_ABI_VERSION);
    a->backend->text(fd.slot, 24, y, 14, line, 0xFF4A5568u);
    y += 40;
    a->backend->text(fd.slot, 24, y, 14, "输入：点击 / 键入 / 中文输入法均走同一 ABI，按 Esc 退出", 0xFF4A5568u);
    y += 28;
    a->backend->text(fd.slot, 24, y, 14, "（此画面由 C 侧绘制，仓颉首帧渲染后会被覆盖）", 0xFF718096u);

    (void)px;
    a->backend->submit(fd.slot);
    a->backend->present(&a->surf);
    a->presented = 1;
}

static void present_now(cw_app* a)
{
    if (!a->backend || !a->dpy || !a->win) return;
    if (!a->presented) {
        draw_placeholder(a);
        return;
    }
    int dropped = cw_render_dropped_frames();
    a->backend->present(&a->surf);
    a->present_pending = 0;
    /* 后端因几何不符丢了帧：补发一次 resize 事件，让上层按当前尺寸整帧重画。 */
    if (cw_render_dropped_frames() != dropped && a->win_w > 0 && a->win_h > 0) {
        double s = a->scale > 0 ? a->scale : 1.0;
        emit(a, CW_EV_WINDOW_RESIZE, a->win_w, a->win_h, a->win_w, a->win_h,
             (float)((double)a->win_w / s), (float)((double)a->win_h / s), 0);
    }
}

/* ---------------- XIM（中文输入） ---------------- */

static void on_preedit_draw(XIC ic, XPointer client_data, XPointer call_data)
{
    (void)ic;
    cw_app* a = (cw_app*)client_data;
    if (!a || !call_data) return;
    XIMPreeditDrawCallbackStruct* d = (XIMPreeditDrawCallbackStruct*)call_data;
    if (d->chg_first != 0 || d->chg_length != 0) return; /* 只处理追加式更新 */
    /* 每次变化先复位再整串重发：仓颉侧的预编辑缓冲因此始终与输入法一致 */
    emit(a, CW_EV_IME_PREEDIT, (int32_t)-1, 0, 0, 0, 0.0f, 0.0f, 0);
    if (d->text && !d->text->encoding_is_wchar && d->text->string.multi_byte) {
        const char* s = d->text->string.multi_byte;
        while (s && *s) {
            uint32_t cp = 0;
            int n = cw_utf8_decode(s, &cp);
            if (n <= 0) break;
            s += n;
            if (cp >= 32) emit(a, CW_EV_IME_PREEDIT, (int32_t)cp, 0, 0, 0, 0.0f, 0.0f, 0);
        }
    }
}

/* 打开输入法上下文。
 * want_preedit = 0（默认）时不走预编辑回调：中文组合输入由输入法自己弹候选窗，
 * 上屏结果仍经 CW_EV_TEXT 送到界面——也就是「不需要预输入也能输中文」。
 * want_preedit = 1 时才用 XIMPreeditCallbacks，由界面内联显示预编辑串。 */
static void im_open(cw_app* a, int want_preedit)
{
    a->im = XOpenIM(a->dpy, NULL, NULL, NULL);
    if (!a->im) return;

    XIMStyles* styles = NULL;
    if (XGetIMValues(a->im, XNQueryInputStyle, &styles, (void*)0) != NULL || !styles) {
        a->im = NULL;
        return;
    }
    int can_cb = 0, can_none = 0;
    for (int i = 0; i < (int)styles->count_styles; ++i) {
        XIMStyle s = styles->supported_styles[i];
        if (s & XIMPreeditCallbacks) can_cb = 1;
        if ((s & XIMPreeditNothing) && (s & XIMStatusNothing)) can_none = 1;
    }
    XFree(styles);

    if (want_preedit && can_cb) {
        a->preedit_cb.client_data = (XPointer)a;
        a->preedit_cb.callback = (XIMProc)on_preedit_draw;
        a->preedit_list = XVaCreateNestedList(0,
            XNPreeditDrawCallback, &a->preedit_cb, (void*)0);
        a->xic = XCreateIC(a->im,
            XNInputStyle, (XIMPreeditCallbacks | XIMStatusNothing),
            XNClientWindow, a->win,
            XNFocusWindow, a->win,
            XNPreeditAttributes, a->preedit_list,
            (void*)0);
    }
    if (!a->xic && can_none) {
        a->xic = XCreateIC(a->im,
            XNInputStyle, (XIMPreeditNothing | XIMStatusNothing),
            XNClientWindow, a->win,
            XNFocusWindow, a->win,
            (void*)0);
    }
    if (!a->xic && a->im) {
        XCloseIM(a->im);
        a->im = NULL;
        return;
    }
    a->xic_ok = 1;
}

/* 运行时切换预编辑：销毁并重建 XIC（UI 线程调用）。 */
static void im_reopen(cw_app* a, int want_preedit)
{
    if (a->xic) { XDestroyIC(a->xic); a->xic = NULL; }
    if (a->preedit_list) { XFree(a->preedit_list); a->preedit_list = NULL; }
    if (a->im) { XCloseIM(a->im); a->im = NULL; }
    a->xic_ok = 0;
    a->im_preedit = want_preedit ? 1 : 0;
    im_open(a, a->im_preedit);
    if (a->xic) {
        XSetICFocus(a->xic);
    }
}

static void im_close(cw_app* a)
{
    if (a->xic) { XDestroyIC(a->xic); a->xic = NULL; }
    if (a->preedit_list) { XFree(a->preedit_list); a->preedit_list = NULL; }
    if (a->im) { XCloseIM(a->im); a->im = NULL; }
    a->xic_ok = 0;
}

/* ---------------- 剪贴板 ---------------- */

static size_t latin1_to_utf8(const unsigned char* s, size_t n, char* out, size_t cap)
{
    size_t o = 0;
    for (size_t i = 0; i < n; ++i) {
        unsigned char c = s[i];
        if (c < 0x80) {
            if (o + 1 > cap) return 0;
            out[o++] = (char)c;
        } else {
            if (o + 2 > cap) return 0;
            out[o++] = (char)(0xC0 | (c >> 6));
            out[o++] = (char)(0x80 | (c & 0x3F));
        }
    }
    return o;
}

/* XCheckIfEvent 谓词：只认本次请求的 SelectionNotify。
 * 注意不能用「XPending + XPutBackEvent」的写法——XPutBackEvent 把事件塞回队首，
 * 下一轮又会取到同一条，非匹配事件会让 UI 线程死循环（实测表现为窗口卡死、关不掉）。 */
static Bool is_our_selection_notify(Display* dpy, XEvent* e, XPointer arg)
{
    (void)dpy;
    Window req = *(Window*)arg;
    return (e->type == SelectionNotify && e->xselection.requestor == req) ? True : False;
}

/* 在 UI 线程上同步取 CLIPBOARD；非匹配事件由 Xlib 留在队列里，交给主循环分发。 */
static cw_status clipboard_fetch_sync(cw_app* a, char* buf, size_t cap, size_t* out_len)
{
    if (out_len) *out_len = 0;
    if (!a->dpy || !a->win) return CW_ERR_CLOSED;

    /* 自己是 owner 时直接读缓存：本函数跑在 UI 线程上，向自己发 SelectionRequest
       没人会处理（处理 SelectionRequest 的也是 UI 线程），会白等到超时。 */
    if (XGetSelectionOwner(a->dpy, a->a_clipboard) == a->win) {
        size_t need = strlen(a->clip_text);
        if (out_len) *out_len = need;
        if (cap == 0 || !buf) return CW_OK;
        if (cap < need + 1) return CW_ERR_BUFFER;
        memcpy(buf, a->clip_text, need + 1);
        return CW_OK;
    }

    Window req = XCreateSimpleWindow(a->dpy, a->win, -100, -100, 1, 1, 0, 0, 0);
    if (!req) return CW_ERR_PLATFORM;

    int notified = 0;
    int got = 0;
    XConvertSelection(a->dpy, a->a_clipboard, a->a_utf8, a->a_prop, req, CurrentTime);
    XFlush(a->dpy);

    uint64_t deadline = now_ns() + 800ull * 1000000ull;
    int fd = ConnectionNumber(a->dpy);
    XEvent notify;
    memset(&notify, 0, sizeof(notify));
    while (now_ns() < deadline) {
        if (XCheckIfEvent(a->dpy, &notify, is_our_selection_notify, (XPointer)&req)) {
            notified = 1;
            got = (notify.xselection.property != None);
            break;
        }
        if (a->quit) break;
        fd_set fds;
        FD_ZERO(&fds);
        FD_SET(fd, &fds);
        struct timeval tv = { 0, 2000 };  /* 2ms */
        select(fd + 1, &fds, NULL, NULL, &tv);
    }

    cw_status rc = CW_ERR_TIMEOUT;
    if (notified && !got) {
        /* 没有 selection owner（空剪贴板/无剪贴板管理器），或对方拒绝本次转换：
           这属于「剪贴板为空」的正常情况，不是错误——与 Win32 侧空剪贴板返回 OK 对齐。 */
        rc = CW_OK;
        if (out_len) *out_len = 0;
    } else if (got) {
        Atom type = None;
        int format = 0;
        unsigned long nitems = 0, after = 0;
        unsigned char* data = NULL;
        if (XGetWindowProperty(a->dpy, req, a->a_prop, 0, 1 << 20, False, AnyPropertyType,
                               &type, &format, &nitems, &after, &data) == Success && data) {
            if (type == a->a_utf8) {
                rc = CW_OK;
                if (out_len) *out_len = (size_t)nitems;
                if (cap >= (size_t)nitems + 1 && buf) {
                    memcpy(buf, data, (size_t)nitems);
                    buf[nitems] = '\0';
                } else if (buf && cap > 0) {
                    rc = CW_ERR_BUFFER;
                }
            } else if (type == XA_STRING || format == 8) {
                /* 老客户端只给 Latin-1：按需转 UTF-8，长度先算后拷 */
                size_t need = 0;
                for (unsigned long i = 0; i < nitems; ++i) need += (data[i] < 0x80) ? 1 : 2;
                if (out_len) *out_len = need;
                rc = CW_OK;
                if (buf && cap >= need + 1) {
                    latin1_to_utf8(data, (size_t)nitems, buf, cap);
                    buf[need] = '\0';
                } else if (buf && cap > 0) {
                    rc = CW_ERR_BUFFER;
                }
            } else {
                rc = CW_ERR_UNSUPPORTED;
            }
            XFree(data);
        }
        XDeleteProperty(a->dpy, req, a->a_prop);
    }
    XDestroyWindow(a->dpy, req);
    XFlush(a->dpy);
    return rc;
}

/* 其他线程（仓颉渲染线程等）请求剪贴板：交给 UI 线程执行，本线程等待完成。 */
static cw_status clipboard_request(cw_app* a, char* buf, size_t cap, size_t* out_len)
{
    pthread_mutex_lock(&a->mu);
    if (a->clip.active) {
        pthread_mutex_unlock(&a->mu);
        return CW_ERR_BUSY;
    }
    a->clip.active = 1;
    a->clip.buf = buf;
    a->clip.cap = cap;
    a->clip.need = 0;
    a->clip.done = 0;
    a->clip.result = CW_ERR_TIMEOUT;
    pthread_mutex_unlock(&a->mu);

    wake_ui(a);

    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    ts.tv_sec += 3;
    pthread_mutex_lock(&a->mu);
    while (!a->clip.done) {
        if (pthread_cond_timedwait(&a->clip_cv, &a->mu, &ts) == ETIMEDOUT) break;
    }
    cw_status rc = a->clip.result;
    size_t need = a->clip.need;
    a->clip.active = 0;
    a->clip.buf = NULL;
    pthread_mutex_unlock(&a->mu);
    if (out_len) *out_len = need;
    return rc;
}

static void service_clipboard(cw_app* a)
{
    if (!a->clip.active) return;
    char* buf = a->clip.buf;
    size_t cap = a->clip.cap;
    size_t need = 0;
    cw_status rc = clipboard_fetch_sync(a, buf, cap, &need);
    pthread_mutex_lock(&a->mu);
    a->clip.result = rc;
    a->clip.need = need;
    a->clip.done = 1;
    pthread_cond_broadcast(&a->clip_cv);
    pthread_mutex_unlock(&a->mu);
}

static void on_selection_request(cw_app* a, XSelectionRequestEvent* r)
{
    XSelectionEvent ev;
    memset(&ev, 0, sizeof(ev));
    ev.type = SelectionNotify;
    ev.requestor = r->requestor;
    ev.selection = r->selection;
    ev.target = r->target;
    ev.time = r->time;
    ev.property = None;

    Atom prop = r->property ? r->property : a->a_prop;
    if (r->target == a->a_targets) {
        Atom list[2] = { a->a_utf8, XA_STRING };
        XChangeProperty(a->dpy, r->requestor, prop, XA_ATOM, 32, PropModeReplace,
                        (unsigned char*)list, 2);
        ev.property = prop;
    } else if (r->target == a->a_utf8 || r->target == XA_STRING) {
        XChangeProperty(a->dpy, r->requestor, prop, a->a_utf8, 8, PropModeReplace,
                        (const unsigned char*)a->clip_text, (int)strlen(a->clip_text));
        ev.property = prop;
    }
    XSendEvent(a->dpy, r->requestor, True, 0, (XEvent*)&ev);
    XFlush(a->dpy);
}

/* ---------------- 事件处理 ---------------- */

static void handle_configure(cw_app* a, XConfigureEvent* ce)
{
    if (ce->width == a->win_w && ce->height == a->win_h) return;
    a->win_w = ce->width;
    a->win_h = ce->height;
    if (a->backend) a->backend->resize(ce->width, ce->height);
    XClearArea(a->dpy, a->win, 0, 0, 0, 0, False);
    double s = a->scale > 0 ? a->scale : 1.0;
    emit(a, CW_EV_WINDOW_RESIZE, ce->width, ce->height, ce->width, ce->height,
         (float)((double)ce->width / s), (float)((double)ce->height / s), 0);
}

static void handle_key(cw_app* a, XKeyEvent* ke, int press)
{
    KeySym ks = NoSymbol;
    char buf[64];
    size_t n = 0;

    if (press) {
        if (a->xic_ok) {
            Status st = 0;
            memset(buf, 0, sizeof(buf));
            n = (size_t)Xutf8LookupString(a->xic, ke, buf, (int)sizeof(buf) - 1, &ks, &st);
            if (st == XLookupChars || st == XLookupBoth) {
                /* 纯文本提交（含中文）：按码点逐个发 TEXT */
            } else {
                n = 0;
            }
            if (st == XLookupChars) ks = NoSymbol;
        } else {
            n = (size_t)XLookupString(ke, buf, (int)sizeof(buf) - 1, &ks, NULL);
        }
    } else {
        n = (size_t)XLookupString(ke, buf, (int)sizeof(buf) - 1, &ks, NULL);
        n = 0;
    }

    uint32_t mods = mods_from_state(ke->state);
    int32_t vk = keysym_to_vk(ks);
    if (vk == 0 && ke->keycode) vk = (int32_t)ke->keycode;

    emit(a, press ? CW_EV_KEY : CW_EV_KEY_UP, vk,
         (mods & CW_MOD_SHIFT) ? 1 : 0,
         (mods & CW_MOD_CONTROL) ? 1 : 0,
         (mods & CW_MOD_ALT) ? 1 : 0,
         0.0f, 0.0f, mods);

    if (press && n > 0 && !(mods & CW_MOD_CONTROL)) {
        char tmp[64];
        memcpy(tmp, buf, n);
        tmp[n] = '\0';
        if (a->xic_ok) {
            const char* s = tmp;
            while (*s) {
                uint32_t cp = 0;
                int k = cw_utf8_decode(s, &cp);
                if (k <= 0) break;
                s += k;
                if (cp >= 32 && cp != 127) emit(a, CW_EV_TEXT, (int32_t)cp, 0, 0, 0, 0.0f, 0.0f, 0);
            }
        } else {
            for (size_t i = 0; i < n; ++i) {
                unsigned char c = (unsigned char)buf[i];
                if (c >= 32 && c != 127) emit(a, CW_EV_TEXT, (int32_t)c, 0, 0, 0, 0.0f, 0.0f, 0);
            }
        }
    }
}

static int32_t button_bit(unsigned int b)
{
    switch (b) {
    case Button1: return CW_BTN_LEFT;
    case Button2: return CW_BTN_MIDDLE;
    case Button3: return CW_BTN_RIGHT;
    default: return 0;
    }
}

static void handle_button(cw_app* a, XButtonEvent* be, int press)
{
    if (be->button == Button4 || be->button == Button5) {
        int32_t delta = (be->button == Button4) ? 1 : -1;
        emit(a, CW_EV_POINTER_WHEEL, be->x, be->y, delta, 0,
             (float)((double)be->x / a->scale), (float)((double)be->y / a->scale),
             mods_from_state(be->state));
        return;
    }
    int32_t bit = button_bit(be->button);
    if (!bit) return;
    emit(a, press ? CW_EV_POINTER_BUTTON : CW_EV_POINTER_BUTTON_UP,
         be->x, be->y, bit, 0,
         (float)((double)be->x / a->scale), (float)((double)be->y / a->scale),
         mods_from_state(be->state) | (uint32_t)bit);
}

/* XI2 触摸 → 合成指针事件：按下/移动/抬起，坐标系与鼠标一致（物理像素） */
static void handle_xi_touch(cw_app* a, XGenericEventCookie* gc)
{
    if (gc->extension != a->xi_opcode || !XGetEventData(a->dpy, gc)) return;
    XIDeviceEvent* dev = (XIDeviceEvent*)gc->data;
    if (!dev) {
        XFreeEventData(a->dpy, gc);
        return;
    }
    int32_t x = (int32_t)dev->event_x;
    int32_t y = (int32_t)dev->event_y;
    switch (gc->evtype) {
    case XI_TouchBegin:
        emit(a, CW_EV_POINTER_BUTTON, x, y, CW_BTN_LEFT, 0,
             (float)((double)x / a->scale), (float)((double)y / a->scale), CW_BTN_LEFT);
        break;
    case XI_TouchUpdate:
        emit(a, CW_EV_POINTER_MOVE, x, y, CW_BTN_LEFT, 0,
             (float)((double)x / a->scale), (float)((double)y / a->scale), CW_BTN_LEFT);
        break;
    case XI_TouchEnd:
        emit(a, CW_EV_POINTER_BUTTON_UP, x, y, CW_BTN_LEFT, 0,
             (float)((double)x / a->scale), (float)((double)y / a->scale), CW_BTN_LEFT);
        break;
    default:
        break;
    }
    XFreeEventData(a->dpy, gc);
}

/* RandR 屏幕变化：重新读取缩放（多屏切换/改分辨率时 DPI 可能变），变化则上报 */
static void handle_rr_change(cw_app* a, XEvent* e)
{
    XRRUpdateConfiguration(e);
    double ns = query_scale(a->dpy);
    if (ns > 0.0 && (ns > a->scale * 1.01 || ns < a->scale * 0.99)) {
        a->scale = ns;
        a->dpi = (int32_t)(96.0 * ns + 0.5);
        int32_t w = a->win_w;
        int32_t h = a->win_h;
        emit(a, CW_EV_DPI, a->dpi, (int32_t)(ns * 100.0f), 0, 0,
             (float)ns, (float)ns, 0);
        if (w > 0 && h > 0) {
            /* 与 handle_configure 一致：a/b 物理、c/d 物理、fx/fy 为 DIP */
            emit(a, CW_EV_WINDOW_RESIZE, w, h, w, h,
                 (float)((double)w / a->scale), (float)((double)h / a->scale), 0);
        }
        if (getenv("CW_DEBUG_X11")) {
            fprintf(stderr, "[cw-x11] randr scale -> %.2f\n", ns);
        }
    }
}

static void handle_event(cw_app* a, XEvent* e)
{
    if (e->type == GenericEvent) {
        handle_xi_touch(a, &e->xcookie);
        return;
    }
    if (a->rr_event_base != 0 && e->type == a->rr_event_base + RRScreenChangeNotify) {
        handle_rr_change(a, e);
        return;
    }
    switch (e->type) {
    case ConfigureNotify:
        handle_configure(a, &e->xconfigure);
        break;
    case Expose:
        if (e->xexpose.count == 0) present_now(a);
        break;
    case ClientMessage:
        if ((Atom)e->xclient.data.l[0] == a->a_wm_delete ||
            (e->xclient.message_type != None && e->xclient.message_type == a->a_wm_delete)) {
            emit(a, CW_EV_WINDOW_CLOSE, 0, 0, 0, 0, 0.0f, 0.0f, 0);
            pthread_mutex_lock(&a->mu);
            a->quit = 1;
            pthread_cond_broadcast(&a->run_cv);
            pthread_mutex_unlock(&a->mu);
        }
        break;
    case KeyPress:
        handle_key(a, &e->xkey, 1);
        break;
    case KeyRelease:
        handle_key(a, &e->xkey, 0);
        break;
    case ButtonPress:
        handle_button(a, &e->xbutton, 1);
        break;
    case ButtonRelease:
        handle_button(a, &e->xbutton, 0);
        break;
    case MotionNotify:
        emit(a, CW_EV_POINTER_MOVE, e->xmotion.x, e->xmotion.y, 0, 0,
             (float)((double)e->xmotion.x / a->scale),
             (float)((double)e->xmotion.y / a->scale),
             mods_from_state(e->xmotion.state));
        break;
    case FocusIn:
        if (a->xic_ok) XSetICFocus(a->xic);
        emit(a, CW_EV_WINDOW_FOCUS, 1, 0, 0, 0, 0.0f, 0.0f, 0);
        break;
    case FocusOut:
        if (a->xic_ok) XUnsetICFocus(a->xic);
        emit(a, CW_EV_WINDOW_FOCUS, 0, 0, 0, 0, 0.0f, 0.0f, 0);
        break;
    case SelectionRequest:
        on_selection_request(a, &e->xselectionrequest);
        break;
    case SelectionClear:
        if (e->xselectionclear.selection == a->a_clipboard) a->clip_text[0] = '\0';
        break;
    default:
        break;
    }
}

/* ---------------- 命令 / 事件分发 ---------------- */

static void apply_cursor(cw_app* a, int64_t kind)
{
    Cursor c = a->cur_arrow;
    switch (kind) {
    case 1: c = a->cur_text; break;
    case 2: c = a->cur_hand; break;
    case 3: c = a->cur_cross; break;
    case 4: c = a->cur_arrow; break;  /* 尺寸光标：MVP 用箭头代替 */
    default: c = a->cur_arrow; break;
    }
    if (c && c != a->cur_current) {
        XDefineCursor(a->dpy, a->win, c);
        a->cur_current = c;
    }
}

static void drain_commands(cw_app* a)
{
    for (;;) {
        pthread_mutex_lock(&a->mu);
        if (!a->cmd_pending) { pthread_mutex_unlock(&a->mu); break; }
        uint32_t cmd = a->cmd;
        int64_t arg = a->cmd_arg;
        a->cmd_pending = 0;
        pthread_mutex_unlock(&a->mu);

        switch (cmd) {
        case CW_CMD_SET_TITLE: {
            const char* t = (const char*)(uintptr_t)arg;
            if (t && t[0]) {
                snprintf(a->title, sizeof(a->title), "%s", t);
                XStoreName(a->dpy, a->win, a->title);
                XChangeProperty(a->dpy, a->win, a->a_net_wm_name, a->a_utf8, 8,
                                PropModeReplace, (const unsigned char*)a->title,
                                (int)strlen(a->title));
                XFlush(a->dpy);
            }
            set_last_error(a, "");
            break;
        }
        case CW_CMD_INVALIDATE:
            present_now(a);
            break;
        case CW_CMD_CLOSE:
            emit(a, CW_EV_WINDOW_CLOSE, 0, 0, 0, 0, 0.0f, 0.0f, 0);
            pthread_mutex_lock(&a->mu);
            a->quit = 1;
            pthread_cond_broadcast(&a->run_cv);
            pthread_mutex_unlock(&a->mu);
            break;
        case CW_CMD_SET_CURSOR:
            apply_cursor(a, arg);
            break;
        case CW_CMD_CLIPBOARD_SET: {
            /* arg 非 0：老路径（调用方给的 C 字符串，必须在 drain 前保持有效）；
             * arg 为 0：cw_clipboard_set 走的异步路径，内容在 g_pending_clip。 */
            char tmp[4096];
            const char* s = (const char*)(uintptr_t)arg;
            if (!s) {
                pthread_mutex_lock(&g_pending_clip_mu);
                snprintf(tmp, sizeof(tmp), "%s", g_pending_clip);
                pthread_mutex_unlock(&g_pending_clip_mu);
                s = tmp;
            }
            snprintf(a->clip_text, sizeof(a->clip_text), "%s", s);
            XSetSelectionOwner(a->dpy, a->a_clipboard, a->win, CurrentTime);
            XFlush(a->dpy);
            break;
        }
        case CW_CMD_IME_PREEDIT: {
            int want = arg != 0 ? 1 : 0;
            if (want != a->im_preedit) {
                im_reopen(a, want);
            }
            break;
        }
        default:
            break;
        }
    }
}

static void drain_events(cw_app* a)
{
    for (int i = 0; i < 64; ++i) {
        cw_event ev;
        pthread_mutex_lock(&a->mu);
        int got = q_pop_locked(a, &ev);
        pthread_mutex_unlock(&a->mu);
        if (!got) return;
        if (ev.kind == CW_EV_QUIT) {
            pthread_mutex_lock(&a->mu);
            a->quit = 1;
            pthread_cond_broadcast(&a->run_cv);
            pthread_mutex_unlock(&a->mu);
        }
        if (a->cb) a->cb(token_of(a), &ev);
    }
}

/* ---------------- UI 线程 ---------------- */

static int x_error_handler(Display* d, XErrorEvent* e)
{
    if (getenv("CW_DEBUG_X11")) {
        char buf[256];
        XGetErrorText(d, e->error_code, buf, sizeof(buf));
        fprintf(stderr, "[cangwu] X error: %s (req %d, code %d)\n", buf, e->request_code, e->error_code);
    }
    return 0;
}

static int open_window(cw_app* a)
{
    a->dpy = XOpenDisplay(NULL);
    if (!a->dpy) {
        set_last_error(a, "XOpenDisplay failed (DISPLAY=%s)", getenv("DISPLAY") ? getenv("DISPLAY") : "");
        return 0;
    }
    a->screen = DefaultScreen(a->dpy);
    a->visual = DefaultVisual(a->dpy, a->screen);
    a->depth = DefaultDepth(a->dpy, a->screen);

    a->scale = query_scale(a->dpy);
    a->dpi = (int32_t)(96.0 * a->scale + 0.5);

    XSetErrorHandler(x_error_handler);
    XrmInitialize();

    /* 让 X 服务器把自动重复合并成连续 KeyPress（不产生中间 KeyRelease），
     * 与 Win32 的 WM_KEYDOWN 重复语义对齐，避免仓颉侧把长按误判为多击。 */
    Bool ar_supported = False;
    XkbSetDetectableAutoRepeat(a->dpy, True, &ar_supported);

    a->a_wm_delete = XInternAtom(a->dpy, "WM_DELETE_WINDOW", False);
    a->a_net_wm_name = XInternAtom(a->dpy, "_NET_WM_NAME", False);
    a->a_utf8 = XInternAtom(a->dpy, "UTF8_STRING", False);
    a->a_clipboard = XInternAtom(a->dpy, "CLIPBOARD", False);
    a->a_prop = XInternAtom(a->dpy, "CW_CLIPBOARD", False);
    a->a_targets = XInternAtom(a->dpy, "TARGETS", False);

    a->cur_arrow = XCreateFontCursor(a->dpy, XC_left_ptr);
    a->cur_text = XCreateFontCursor(a->dpy, XC_xterm);
    a->cur_hand = XCreateFontCursor(a->dpy, XC_hand2);
    a->cur_cross = XCreateFontCursor(a->dpy, XC_crosshair);
    a->cur_current = a->cur_arrow;

    int32_t pw = (int32_t)((double)a->req_w * a->scale + 0.5);
    int32_t ph = (int32_t)((double)a->req_h * a->scale + 0.5);
    if (pw < 1) pw = 1;
    if (ph < 1) ph = 1;

    XSetWindowAttributes attrs;
    memset(&attrs, 0, sizeof(attrs));
    attrs.background_pixmap = None;
    attrs.border_pixel = BlackPixel(a->dpy, a->screen);
    attrs.event_mask = StructureNotifyMask | ExposureMask | KeyPressMask | KeyReleaseMask |
                       ButtonPressMask | ButtonReleaseMask | PointerMotionMask |
                       FocusChangeMask;
    attrs.cursor = a->cur_arrow;

    a->win = XCreateWindow(a->dpy, RootWindow(a->dpy, a->screen),
                           0, 0, (unsigned)pw, (unsigned)ph, 0,
                           a->depth, InputOutput, a->visual,
                           CWBackPixmap | CWBorderPixel | CWEventMask | CWCursor, &attrs);
    if (!a->win) {
        set_last_error(a, "XCreateWindow failed");
        return 0;
    }
    a->win_w = pw;
    a->win_h = ph;
    a->surf.dpy = a->dpy;
    a->surf.win = a->win;
    a->surf.visual = a->visual;
    a->surf.screen = a->screen;
    a->surf.depth = a->depth;

    Atom protocols[1] = { a->a_wm_delete };
    XSetWMProtocols(a->dpy, a->win, protocols, 1);
    XStoreName(a->dpy, a->win, a->title);
    XChangeProperty(a->dpy, a->win, a->a_net_wm_name, a->a_utf8, 8, PropModeReplace,
                    (const unsigned char*)a->title, (int)strlen(a->title));

    XClassHint hint;
    hint.res_name = (char*)"cangwu";
    hint.res_class = (char*)"Cangwu";
    XSetClassHint(a->dpy, a->win, &hint);

    /* 尺寸约束：最小 320x240 DIP（避免极小尺寸时布局算出 0 宽、acquireFrame 白等重试）；
     * resizable=0 时再额外固定窗口大小。 */
    {
        XSizeHints* sh = XAllocSizeHints();
        if (sh) {
            int32_t minw = (int32_t)(320.0 * (a->scale > 0.0 ? a->scale : 1.0));
            int32_t minh = (int32_t)(240.0 * (a->scale > 0.0 ? a->scale : 1.0));
            if (!a->resizable) {
                sh->flags = PMinSize | PMaxSize | PBaseSize;
                sh->min_width = sh->max_width = pw;
                sh->min_height = sh->max_height = ph;
                sh->base_width = pw;
                sh->base_height = ph;
            } else {
                sh->flags = PMinSize | PBaseSize;
                sh->min_width = minw;
                sh->min_height = minh;
                sh->base_width = 0;
                sh->base_height = 0;
            }
            XSetWMNormalHints(a->dpy, a->win, sh);
            XFree(sh);
        }
    }

    setup_extensions(a);
    XMapWindow(a->dpy, a->win);
    XFlush(a->dpy);
    return 1;
}

static void* ui_thread_main(void* arg)
{
    cw_app* a = (cw_app*)arg;

    if (!open_window(a)) {
        pthread_mutex_lock(&a->mu);
        a->ready = 1;
        a->ready_status = CW_ERR_PLATFORM;
        pthread_cond_broadcast(&a->ready_cv);
        pthread_mutex_unlock(&a->mu);
        return NULL;
    }

    im_open(a, a->im_preedit);

    /* 逻辑像素 → 物理像素：Cangjie 传入的是 DIP（Windows 下乘 GetDpiForWindow 后取整） */
    int32_t pw = a->win_w;
    int32_t ph = a->win_h;
    if (a->backend->init(&a->surf, pw, ph) != CW_OK) {
        set_last_error(a, "render backend init failed");
        pthread_mutex_lock(&a->mu);
        a->ready = 1;
        a->ready_status = CW_ERR_PLATFORM;
        pthread_cond_broadcast(&a->ready_cv);
        pthread_mutex_unlock(&a->mu);
        im_close(a);
        return NULL;
    }

    pthread_mutex_lock(&a->mu);
    a->ready = 1;
    a->ready_status = CW_OK;
    pthread_cond_broadcast(&a->ready_cv);
    pthread_mutex_unlock(&a->mu);

    draw_placeholder(a);
    emit(a, CW_EV_WINDOW_RESIZE, pw, ph, pw, ph,
         (float)((double)pw / a->scale), (float)((double)ph / a->scale), 0);
    if (a->scale != 1.0) {
        emit(a, CW_EV_DPI, (int32_t)(96.0 * a->scale + 0.5), (int32_t)(a->scale * 100.0f),
             0, 0, (float)a->scale, (float)a->scale, 0);
    }

    for (;;) {
        pthread_mutex_lock(&a->mu);
        int quit = a->quit;
        pthread_mutex_unlock(&a->mu);
        if (quit) break;

        service_clipboard(a);

        while (XPending(a->dpy)) {
            XEvent e;
            XNextEvent(a->dpy, &e);
            /* 先让输入法过滤（中文预编辑/本地热键），被吃掉的事件不分发 */
            if (XFilterEvent(&e, a->win)) {
                continue;
            }
            handle_event(a, &e);
            pthread_mutex_lock(&a->mu);
            quit = a->quit;
            pthread_mutex_unlock(&a->mu);
            if (quit) break;
        }
        if (quit) break;

        drain_commands(a);
        drain_events(a);

        pthread_mutex_lock(&a->mu);
        quit = a->quit;
        pthread_mutex_unlock(&a->mu);
        if (quit) break;

        if (a->present_pending) present_now(a);

        int fd = ConnectionNumber(a->dpy);
        fd_set fds;
        FD_ZERO(&fds);
        FD_SET(fd, &fds);
        struct timeval tv = { 0, 8000 };  /* 8ms：兼顾延时与 CPU */
        select(fd + 1, &fds, NULL, NULL, &tv);
    }

    im_close(a);
    return NULL;
}

/* ---------------- ABI 实现 ---------------- */

CW_API uint32_t CW_CALL cw_abi_version(void)
{
    return CW_ABI_VERSION;
}

CW_API cw_status CW_CALL cw_app_create(const cw_window_desc* d, cw_event_fn cb, uint64_t* out_app)
{
    if (out_app) *out_app = 0;
    if (!d || !out_app || !cb) return CW_ERR_INVALID;
    if (d->size < (uint32_t)sizeof(cw_window_desc)) return CW_ERR_INVALID;
    if (d->abi_version != CW_ABI_VERSION) return CW_ERR_UNSUPPORTED;

    pthread_once(&g_once, app_once_init);

    pthread_mutex_lock(&g_app.mu);
    if (g_app.state != CW_ST_FREE && g_app.state != CW_ST_CLOSED) {
        pthread_mutex_unlock(&g_app.mu);
        return CW_ERR_BUSY;
    }
    memset(&g_app.last_error, 0, sizeof(g_app.last_error));
    g_app.q.head = g_app.q.tail = 0;
    g_app.cmd_pending = 0;
    g_app.clip.active = 0;
    g_app.clip.done = 0;
    g_app.quit = 0;
    g_app.ready = 0;
    g_app.presented = 0;
    g_app.present_pending = 0;
    g_app.clip_text[0] = '\0';
    g_app.dpy = NULL;
    g_app.win = 0;
    g_app.im = NULL;
    g_app.xic = NULL;
    g_app.xic_ok = 0;
    g_app.preedit_list = NULL;
    /* 默认不预编辑：中文等组合输入直接上屏，候选窗由输入法绘制。
     * 需要内联预编辑可以调用 CW_CMD_IME_PREEDIT，或在启动前设 CW_IME_PREEDIT=1。 */
    {
        const char* env_pre = getenv("CW_IME_PREEDIT");
        g_app.im_preedit = (env_pre && env_pre[0] == '1') ? 1 : 0;
    }
    g_app.cb = cb;
    g_app.req_w = d->width;
    g_app.req_h = d->height;
    g_app.resizable = d->resizable ? 1 : 0;
    snprintf(g_app.title, sizeof(g_app.title), "%s", d->title_utf8 ? d->title_utf8 : "Cangwu");
#ifdef CW_RENDER_SKIA
    g_app.backend = &cw_render_skia;
#else
    g_app.backend = &cw_render_cpu;
#endif
    g_app.state = CW_ST_CREATING;
    pthread_mutex_unlock(&g_app.mu);

    /* 进程级初始化：Xlib 线程安全 + locale（XIM 依赖 LC_CTYPE） */
    XInitThreads();
    static int locale_done = 0;
    if (!locale_done) {
        setlocale(LC_CTYPE, "");
        XSetLocaleModifiers("");
        locale_done = 1;
    }
    if (cw_text_init() != 0) {
        fprintf(stderr, "[cangwu] text init failed; measure/draw disabled\n");
    }
    g_app.scale = 1.0;   /* 窗口线程 open_window 中按 Xft.dpi 覆盖 */

    if (pthread_create(&g_app.ui_tid, NULL, ui_thread_main, &g_app) != 0) {
        pthread_mutex_lock(&g_app.mu);
        g_app.state = CW_ST_FREE;
        pthread_mutex_unlock(&g_app.mu);
        return CW_ERR_PLATFORM;
    }

    /* 等待 UI 线程就绪（窗口 + 输入法 + 后端），上限 10s */
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    ts.tv_sec += 10;
    pthread_mutex_lock(&g_app.mu);
    while (!g_app.ready) {
        if (pthread_cond_timedwait(&g_app.ready_cv, &g_app.mu, &ts) == ETIMEDOUT) break;
    }
    cw_status rc = g_app.ready ? g_app.ready_status : CW_ERR_TIMEOUT;
    if (rc == CW_OK) {
        g_app.state = CW_ST_RUNNING;
        *out_app = token_of(&g_app);
    } else {
        g_app.state = CW_ST_FREE;
    }
    pthread_mutex_unlock(&g_app.mu);
    return rc;
}

CW_API cw_status CW_CALL cw_app_run(uint64_t app, int32_t* out_exit)
{
    cw_app* a = app_from(app);
    if (!a) return closed_status();
    if (out_exit) *out_exit = 0;
    pthread_mutex_lock(&a->mu);
    while (!a->quit) pthread_cond_wait(&a->run_cv, &a->mu);
    pthread_mutex_unlock(&a->mu);
    return CW_OK;
}

CW_API cw_status CW_CALL cw_app_post(uint64_t app, const cw_event* ev)
{
    cw_app* a = app_from(app);
    if (!a || !ev) return closed_status();
    if (ev->size < (uint32_t)sizeof(cw_event)) return CW_ERR_INVALID;
    if (ev->kind != CW_EV_QUIT && (ev->kind < 1 || ev->kind > 31)) return CW_ERR_INVALID;
    pthread_mutex_lock(&a->mu);
    int ok = q_push_locked(a, ev);
    pthread_mutex_unlock(&a->mu);
    if (!ok) return CW_ERR_QUEUE_FULL;
    wake_ui(a);
    return CW_OK;
}

CW_API cw_status CW_CALL cw_app_post_cmd(uint64_t app, uint32_t cmd, int64_t arg)
{
    cw_app* a = app_from(app);
    if (!a) return closed_status();
    if (cmd < 1 || cmd > 6) return CW_ERR_INVALID;
    pthread_mutex_lock(&a->mu);
    if (a->cmd_pending) {
        pthread_mutex_unlock(&a->mu);
        return CW_ERR_QUEUE_FULL;
    }
    a->cmd = cmd;
    a->cmd_arg = arg;
    a->cmd_pending = 1;
    pthread_mutex_unlock(&a->mu);
    wake_ui(a);
    return CW_OK;
}

CW_API cw_status CW_CALL cw_frame_acquire(uint64_t app, cw_frame_desc* out)
{
    cw_app* a = app_from(app);
    if (!a || !out) return closed_status();
    if (out->size < (uint32_t)sizeof(cw_frame_desc)) return CW_ERR_INVALID;
    if (!a->backend) return CW_ERR_CLOSED;
    cw_status rc = a->backend->acquire(out);
    if (rc == CW_OK && out->format != CW_FMT_BGRA8) {
        out->format = CW_FMT_RGBA8;
        a->backend->release(out->slot);
        return CW_ERR_UNSUPPORTED;
    }
    return rc;
}

CW_API cw_status CW_CALL cw_frame_submit(uint64_t app, uint32_t slot)
{
    cw_app* a = app_from(app);
    if (!a || !a->backend) return closed_status();
    cw_status rc = a->backend->submit(slot);
    if (rc == CW_OK) {
        a->present_pending = 1;
        wake_ui(a);
    }
    return rc;
}

CW_API cw_status CW_CALL cw_frame_submit_rect(uint64_t app, uint32_t slot,
                                              int32_t dx, int32_t dy,
                                              int32_t dw, int32_t dh)
{
    cw_app* a = app_from(app);
    if (!a || !a->backend) return closed_status();
    cw_status rc = a->backend->submit_rect(slot, dx, dy, dw, dh);
    if (rc != CW_OK) rc = a->backend->submit(slot);
    if (rc == CW_OK) {
        a->present_pending = 1;
        wake_ui(a);
    }
    return rc;
}

CW_API cw_status CW_CALL cw_frame_release(uint64_t app, uint32_t slot)
{
    cw_app* a = app_from(app);
    if (!a || !a->backend) return closed_status();
    return a->backend->release(slot);
}

CW_API cw_status CW_CALL cw_frame_fill_rect(uint64_t app, uint32_t slot, int32_t x, int32_t y,
                                            int32_t w, int32_t h, uint32_t color)
{
    cw_app* a = app_from(app);
    if (!a || !a->backend) return closed_status();
    return a->backend->fill_rect(slot, x, y, w, h, color);
}

CW_API cw_status CW_CALL cw_frame_clip(uint64_t app, uint32_t slot,
                                       int32_t x, int32_t y, int32_t w, int32_t h)
{
    cw_app* a = app_from(app);
    if (!a || !a->backend) return closed_status();
    if (getenv("CW_DEBUG_CLIP")) fprintf(stderr, "[cw-x11] clip slot=%u %d,%d %dx%d\n", slot, x, y, w, h);
    cw_render_cpu_clip(slot, x, y, w, h);
    return CW_OK;
}

CW_API cw_status CW_CALL cw_frame_text(uint64_t app, uint32_t slot,
                                       int32_t x, int32_t y, int32_t px,
                                       const char* utf8, uint32_t color)
{
    cw_app* a = app_from(app);
    if (!a || !a->backend) return closed_status();
    return a->backend->text(slot, x, y, px, utf8, color);
}

CW_API int32_t CW_CALL cw_measure_text(const char* utf8, int32_t px)
{
    return cw_text_measure(px, utf8);
}

CW_API cw_status CW_CALL cw_display_scale(uint64_t app, float* out_scale)
{
    cw_app* a = app_from(app);
    if (!a || !out_scale) return closed_status();
    *out_scale = (float)a->scale;
    return CW_OK;
}

CW_API cw_status CW_CALL cw_clipboard_get(char* buf, size_t cap, size_t* out_len)
{
    if (!out_len) return CW_ERR_INVALID;
    *out_len = 0;
    /* ABI 注明「仅回调内」：回调由 UI 线程执行，因此这里直接同步取 */
    cw_app* a = &g_app;
    if (a->state != CW_ST_RUNNING && a->state != CW_ST_CLOSING) return closed_status();
    if (pthread_equal(pthread_self(), a->ui_tid)) {
        return clipboard_fetch_sync(a, buf, cap, out_len);
    }
    return clipboard_request(a, buf, cap, out_len);
}

CW_API cw_status CW_CALL cw_clipboard_set(const char* utf8, size_t len)
{
    cw_app* a = &g_app;
    if (a->state != CW_ST_RUNNING && a->state != CW_ST_CLOSING) return closed_status();

    size_t n = utf8 ? strlen(utf8) : 0;
    if (len > 0 && len < n) n = len;
    if (n > sizeof(g_pending_clip) - 1) n = sizeof(g_pending_clip) - 1;

    pthread_mutex_lock(&g_pending_clip_mu);
    if (n > 0) memcpy(g_pending_clip, utf8, n);
    g_pending_clip[n] = '\0';
    pthread_mutex_unlock(&g_pending_clip_mu);

    cw_status st = cw_app_post_cmd((uint64_t)(uintptr_t)a, CW_CMD_CLIPBOARD_SET, 0);
    if (st != CW_OK) {
        /* 命令槽被占：内容已留在暂存区，下一次成功的 CLIPBOARD_SET 才会生效，
         * 这里如实返回 BUSY，调用方可以重试。 */
        return st == CW_ERR_QUEUE_FULL ? CW_ERR_BUSY : st;
    }
    return CW_OK;
}

CW_API void CW_CALL cw_app_destroy(uint64_t app)
{
    if (app != token_of(&g_app)) return;
    cw_app* a = &g_app;
    pthread_mutex_lock(&a->mu);
    if (a->state != CW_ST_RUNNING && a->state != CW_ST_CLOSING) {
        pthread_mutex_unlock(&a->mu);
        return;
    }
    if (pthread_equal(pthread_self(), a->ui_tid)) {
        set_last_error(a, "cw_app_destroy called on UI thread");
        pthread_mutex_unlock(&a->mu);
        return;
    }
    a->state = CW_ST_CLOSING;
    a->quit = 1;
    pthread_cond_broadcast(&a->run_cv);
    pthread_cond_broadcast(&a->clip_cv);
    pthread_mutex_unlock(&a->mu);

    /* 等 UI 线程收尾；超时不强拆（避免释放运行中线程还在用的 X 资源） */
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    ts.tv_sec += 5;
    int joined = (pthread_timedjoin_np(a->ui_tid, NULL, &ts) == 0);

    if (joined && a->backend) a->backend->shutdown();
    if (a->dpy) {
        if (a->win) XDestroyWindow(a->dpy, a->win);
        XCloseDisplay(a->dpy);
    }
    a->dpy = NULL;
    a->win = 0;
    a->backend = NULL;
    a->xic = NULL;
    a->im = NULL;
    a->cb = NULL;

    pthread_mutex_lock(&a->mu);
    a->state = CW_ST_CLOSED;
    pthread_mutex_unlock(&a->mu);
}

CW_API cw_status CW_CALL cw_last_error(char* buf, size_t cap)
{
    if (!buf || cap == 0) return CW_ERR_INVALID;
    pthread_mutex_lock(&g_app.mu);
    snprintf(buf, cap, "%s", g_app.last_error);
    pthread_mutex_unlock(&g_app.mu);
    return CW_OK;
}

#ifndef CW_HAVE_ATSPI
/* ---------------- 无障碍桩（共享库缺失时静默降级） ---------------- */

CW_API void CW_CALL cw_uia_publish_begin(void) {}
CW_API void CW_CALL cw_uia_publish_node(int32_t kind, int32_t x, int32_t y,
                                        int32_t width, int32_t height,
                                        const char* name, int32_t state)
{
    (void)kind; (void)x; (void)y; (void)width; (void)height; (void)name; (void)state;
}
CW_API void CW_CALL cw_uia_publish_end(void) {}

/* 带值的节点：Linux 侧暂无 AT-SPI 桥，与 cw_uia_publish_node 一样是空实现 */
CW_API void CW_CALL cw_uia_publish_node2(int32_t kind, int32_t x, int32_t y,
                                         int32_t width, int32_t height,
                                         const char* name, const char* value, int32_t state)
{
    (void)kind; (void)x; (void)y; (void)width; (void)height;
    (void)name; (void)value; (void)state;
}
#endif /* CW_HAVE_ATSPI */
