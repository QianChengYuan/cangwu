/* native/src/test/x11_capture.c —— Linux/X11 像素抓取校验工具
 *
 * 用途：在没有 xwd/import 的最小 WSLg 环境里验证平台层「真的画到屏幕」。
 * 按 WM_CLASS 找到苍梧窗口，XGetImage 抓像素并写成 PPM(P6)，再交给
 * scripts/ppm2png.py 转 PNG 人工/自动比对。
 *
 * 构建：gcc -O2 -o tmp_linux/xcap native/src/test/x11_capture.c -lX11
 * 用法：./xcap [wm_class_substring] [out.ppm]
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <X11/Xlib.h>
#include <X11/Xatom.h>
#include <X11/Xutil.h>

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
    for (unsigned int i = 0; i < n && !found; ++i) {
        found = find_rec(d, kids[i], want, depth - 1);
    }
    if (kids) XFree(kids);
    return found;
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
    const char* out = argc > 2 ? argv[2] : "capture.ppm";
    Display* d = XOpenDisplay(NULL);
    if (!d) {
        fprintf(stderr, "xcap: XOpenDisplay failed (DISPLAY=%s)\n",
                getenv("DISPLAY") ? getenv("DISPLAY") : "");
        return 1;
    }
    XSetErrorHandler(ignore_x_error);
    Window win = find_rec(d, DefaultRootWindow(d), want, 4);
    if (!win) {
        fprintf(stderr, "xcap: window with WM_CLASS '%s' not found\n", want);
        XCloseDisplay(d);
        return 2;
    }
    XWindowAttributes a;
    if (!XGetWindowAttributes(d, win, &a)) {
        fprintf(stderr, "xcap: XGetWindowAttributes failed\n");
        XCloseDisplay(d);
        return 3;
    }
    printf("window 0x%lx %dx%d at %d,%d\n", (unsigned long)win, a.width, a.height, a.x, a.y);

    XImage* img = XGetImage(d, win, 0, 0, (unsigned)a.width, (unsigned)a.height, AllPlanes, ZPixmap);
    if (!img) {
        fprintf(stderr, "xcap: XGetImage failed\n");
        XCloseDisplay(d);
        return 4;
    }
    FILE* f = fopen(out, "wb");
    if (!f) {
        fprintf(stderr, "xcap: cannot write %s\n", out);
        XDestroyImage(img);
        XCloseDisplay(d);
        return 5;
    }
    fprintf(f, "P6\n%d %d\n255\n", img->width, img->height);
    for (int y = 0; y < img->height; ++y) {
        for (int x = 0; x < img->width; ++x) {
            unsigned long p = XGetPixel(img, x, y);
            unsigned char rgb[3] = {
                (unsigned char)((p >> 16) & 0xFF),
                (unsigned char)((p >> 8) & 0xFF),
                (unsigned char)(p & 0xFF)
            };
            fwrite(rgb, 1, 3, f);
        }
    }
    fclose(f);
    XDestroyImage(img);
    XCloseDisplay(d);
    printf("saved %s\n", out);
    return 0;
}
