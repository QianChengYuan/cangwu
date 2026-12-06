/* native/src/test/x11_input.c —— Linux/X11 合成输入校验工具
 *
 * 用途：在无 xdotool 的环境里向苍梧窗口投递合成的鼠标/键盘/尺寸事件，
 * 验证「X 事件 → ABI 事件队列 → 仓颉回调 → 重绘」整条链路。
 *
 * 构建：gcc -O2 -o tmp_linux/xsend native/src/test/x11_input.c -lX11
 * 用法：./xsend [wm_class] [demo|esc|ctrlq|resize|keys|wheel|bar|close]
 *   demo   点击「点我 +1」→ 点击输入框 → 键入 ab（默认）
 *   esc    发送 Escape（清焦点）
 *   ctrlq  发送 Ctrl+Q（纯键盘关闭，无窗口管理器时用）
 *   resize 把窗口调整为 960x680（验证 ConfigureNotify → WINDOW_RESIZE → 整帧重绘）
 *   close  模拟 WM 关闭按钮（WM_DELETE_WINDOW → 应用正常退出）
 */
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <X11/keysym.h>

static int match_class(Display* d, Window w, const char* want)
{
    XClassHint h;
    memset(&h, 0, sizeof(h));
    if (!XGetClassHint(d, w, &h)) return 0;
    int ok = (h.res_name && strstr(h.res_name, want)) ||
             (h.res_class && strstr(h.res_class, want));
    if (h.res_name) XFree(h.res_name);
    if (h.res_class) XFree(h.res_class);
    return ok;
}

static Window find_rec(Display* d, Window w, const char* want, int depth)
{
    if (match_class(d, w, want)) return w;
    if (depth <= 0) return 0;
    Window root, parent, *kids = NULL;
    unsigned int n = 0;
    if (!XQueryTree(d, w, &root, &parent, &kids, &n)) return 0;
    Window found = 0;
    for (unsigned int i = 0; i < n && !found; ++i) found = find_rec(d, kids[i], want, depth - 1);
    if (kids) XFree(kids);
    return found;
}

static void send_button(Display* d, Window w, int x, int y, int press)
{
    XEvent e;
    memset(&e, 0, sizeof(e));
    e.xbutton.type = press ? ButtonPress : ButtonRelease;
    e.xbutton.display = d;
    e.xbutton.window = w;
    e.xbutton.root = DefaultRootWindow(d);
    e.xbutton.x = x;
    e.xbutton.y = y;
    e.xbutton.x_root = x;
    e.xbutton.y_root = y;
    e.xbutton.button = Button1;
    e.xbutton.state = 0;
    e.xbutton.same_screen = True;
    e.xbutton.time = CurrentTime;
    XSendEvent(d, w, True, press ? ButtonPressMask : ButtonReleaseMask, &e);
    XFlush(d);
}

static void send_key_mod(Display* d, Window w, KeySym ks, unsigned int state)
{
    KeyCode kc = XKeysymToKeycode(d, ks);
    if (!kc) {
        fprintf(stderr, "xsend: no keycode for keysym 0x%lx\n", (unsigned long)ks);
        return;
    }
    for (int press = 1; press >= 0; --press) {
        XEvent e;
        memset(&e, 0, sizeof(e));
        e.xkey.type = press ? KeyPress : KeyRelease;
        e.xkey.display = d;
        e.xkey.window = w;
        e.xkey.root = DefaultRootWindow(d);
        e.xkey.keycode = kc;
        e.xkey.state = state;
        e.xkey.same_screen = True;
        e.xkey.time = CurrentTime;
        XSendEvent(d, w, True, press ? KeyPressMask : KeyReleaseMask, &e);
        XFlush(d);
        usleep(20000);
    }
}

static void send_key(Display* d, Window w, KeySym ks)
{
    send_key_mod(d, w, ks, 0);
}

static int ignore_x_error(Display* d, XErrorEvent* e)
{
    (void)d;
    (void)e;
    return 0;
}

int main(int argc, char** argv)
{
    const char* want = argc > 1 ? argv[1] : "cangwu";
    const char* mode = argc > 2 ? argv[2] : "demo";
    Display* d = XOpenDisplay(NULL);
    if (!d) {
        fprintf(stderr, "xsend: XOpenDisplay failed\n");
        return 1;
    }
    /* 应用可能在按键按下后立刻销毁窗口，随后的 KeyRelease 会撞 BadWindow，
     * 这里的错误一律忽略（校验工具不需要因竞态失败）。 */
    XSetErrorHandler(ignore_x_error);
    Window w = find_rec(d, DefaultRootWindow(d), want, 4);
    if (!w) {
        fprintf(stderr, "xsend: window with WM_CLASS '%s' not found\n", want);
        XCloseDisplay(d);
        return 2;
    }
    printf("target window 0x%lx mode=%s\n", (unsigned long)w, mode);

    if (strcmp(mode, "esc") == 0) {
        send_key(d, w, XK_Escape);
        printf("escape sent\n");
    } else if (strcmp(mode, "ctrlq") == 0) {
        /* 纯键盘退出路径：Ctrl+Q（WSLg 没有标题栏关闭按钮时用） */
        send_key_mod(d, w, XK_q, ControlMask);
        printf("ctrl+q sent\n");
    } else if (strcmp(mode, "close") == 0) {
        /* 模拟窗口管理器的关闭按钮：WM_PROTOCOLS + WM_DELETE_WINDOW */
        Atom wm_protocols = XInternAtom(d, "WM_PROTOCOLS", False);
        Atom wm_delete = XInternAtom(d, "WM_DELETE_WINDOW", False);
        XEvent e;
        memset(&e, 0, sizeof(e));
        e.xclient.type = ClientMessage;
        e.xclient.display = d;
        e.xclient.window = w;
        e.xclient.message_type = wm_protocols;
        e.xclient.format = 32;
        e.xclient.data.l[0] = (long)wm_delete;
        e.xclient.data.l[1] = CurrentTime;
        XSendEvent(d, w, False, NoEventMask, &e);
        XFlush(d);
        printf("wm_delete sent\n");
        usleep(400000);
    } else if (strcmp(mode, "resize") == 0) {
        XResizeWindow(d, w, 960, 680);
        XFlush(d);
        usleep(600000);
        printf("resize sent\n");
    } else if (strncmp(mode, "click:", 6) == 0) {
        /* 任意坐标点击：click:X,Y（DIP 坐标，窗口内） */
        int cx = 0;
        int cy = 0;
        if (sscanf(mode + 6, "%d,%d", &cx, &cy) != 2) {
            fprintf(stderr, "usage: click:X,Y\n");
            return 2;
        }
        XEvent m;
        memset(&m, 0, sizeof(m));
        m.xmotion.type = MotionNotify;
        m.xmotion.display = d;
        m.xmotion.window = w;
        m.xmotion.root = DefaultRootWindow(d);
        m.xmotion.x = cx;
        m.xmotion.y = cy;
        m.xmotion.same_screen = True;
        XSendEvent(d, w, False, PointerMotionMask, &m);
        XEvent b;
        memset(&b, 0, sizeof(b));
        b.xbutton.type = ButtonPress;
        b.xbutton.display = d;
        b.xbutton.window = w;
        b.xbutton.root = DefaultRootWindow(d);
        b.xbutton.x = cx;
        b.xbutton.y = cy;
        b.xbutton.button = 1;
        b.xbutton.same_screen = True;
        XSendEvent(d, w, False, ButtonPressMask, &b);
        usleep(60000);
        b.xbutton.type = ButtonRelease;
        XSendEvent(d, w, False, ButtonReleaseMask, &b);
        XFlush(d);
        usleep(300000);
        printf("click sent at %d,%d\n", cx, cy);
    } else if (strcmp(mode, "keys") == 0) {
        /* 键盘导航回归：Down ×3 → PageDown → Home → End（虚拟化列表的选中移动） */
        send_key(d, w, XK_Down);
        send_key(d, w, XK_Down);
        send_key(d, w, XK_Down);
        usleep(150000);
        send_key(d, w, XK_Next);
        usleep(150000);
        send_key(d, w, XK_Home);
        usleep(150000);
        send_key(d, w, XK_End);
        printf("keys sent\n");
    } else if (strcmp(mode, "bar") == 0) {
        /* 按住右侧滚动条向下拖：验证滚动条可交互（表格/列表/滚动容器共用同一套热区） */
        Window child = 0;
        int rx = 0, ry = 0;
        XTranslateCoordinates(d, w, DefaultRootWindow(d), 578, 100, &rx, &ry, &child);
        XEvent e;
        memset(&e, 0, sizeof(e));
        e.xbutton.display = d;
        e.xbutton.window = w;
        e.xbutton.root = DefaultRootWindow(d);
        e.xbutton.button = Button1;
        e.xbutton.same_screen = True;
        e.xbutton.x = 578;
        e.xbutton.y = 100;
        e.xbutton.x_root = rx;
        e.xbutton.y_root = ry;
        e.xbutton.type = ButtonPress;
        XSendEvent(d, w, False, ButtonPressMask, &e);
        XFlush(d);
        usleep(80 * 1000);
        int yy;
        for (yy = 130; yy <= 320; yy += 30) {
            XEvent m;
            memset(&m, 0, sizeof(m));
            m.xmotion.type = MotionNotify;
            m.xmotion.display = d;
            m.xmotion.window = w;
            m.xmotion.root = DefaultRootWindow(d);
            m.xmotion.same_screen = True;
            m.xmotion.x = 578;
            m.xmotion.y = yy;
            m.xmotion.x_root = rx;
            m.xmotion.y_root = ry + (yy - 100);
            m.xmotion.state = Button1Mask;
            XSendEvent(d, w, False, PointerMotionMask, &m);
            XFlush(d);
            usleep(40 * 1000);
        }
        e.xbutton.type = ButtonRelease;
        e.xbutton.y = 320;
        XSendEvent(d, w, False, ButtonReleaseMask, &e);
        XFlush(d);
        usleep(120 * 1000);
        printf("scrollbar drag sent\n");
        XCloseDisplay(d);
        return 0;
    } else if (strcmp(mode, "wheel") == 0) {
        /* 滚轮：向下 3 格（Button5）再向上 1 格（Button4），指向窗口中心 */
        Window child = 0;
        int rx = 0;
        int ry = 0;
        XTranslateCoordinates(d, w, DefaultRootWindow(d), 200, 300, &rx, &ry, &child);
        XEvent e;
        memset(&e, 0, sizeof(e));
        e.xbutton.type = ButtonPress;
        e.xbutton.display = d;
        e.xbutton.window = w;
        e.xbutton.root = DefaultRootWindow(d);
        e.xbutton.x = 200;
        e.xbutton.y = 300;
        e.xbutton.x_root = rx;
        e.xbutton.y_root = ry;
        int i;
        for (i = 0; i < 3; i++) {
            e.xbutton.button = 5;
            XSendEvent(d, w, False, ButtonPressMask, &e);
            e.xbutton.type = ButtonRelease;
            XSendEvent(d, w, False, ButtonReleaseMask, &e);
            e.xbutton.type = ButtonPress;
        }
        e.xbutton.button = 4;
        XSendEvent(d, w, False, ButtonPressMask, &e);
        e.xbutton.type = ButtonRelease;
        XSendEvent(d, w, False, ButtonReleaseMask, &e);
        XFlush(d);
        usleep(400000);
        printf("wheel sent\n");
    } else {
        /* 1) 点击「点我 +1」按钮（counter 示例默认布局，逻辑像素 70,286） */
        send_button(d, w, 70, 286, 1);
        usleep(40000);
        send_button(d, w, 70, 286, 0);
        usleep(300000);

        /* 2) 点击输入框，再键入 ab */
        send_button(d, w, 200, 210, 1);
        usleep(40000);
        send_button(d, w, 200, 210, 0);
        usleep(200000);
        send_key(d, w, XK_a);
        usleep(120000);
        send_key(d, w, XK_b);
        usleep(400000);
        printf("events sent\n");
    }
    XCloseDisplay(d);
    return 0;
}
