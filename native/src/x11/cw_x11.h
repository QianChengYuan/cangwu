/* native/src/x11/cw_x11.h —— X11 平台层与渲染后端共享的最小上下文
 *
 * cw_render.h 的 vtable 用 void* hwnd 承载「平台窗口句柄」。Win32 下就是 HWND；
 * X11 下它是一个 cw_x11_surface（Display/Window/Visual/深度）。后端只读该结构，
 * 不拥有其中任何资源（生命周期由 cw_x11.c 管理）。
 */
#ifndef CW_X11_H
#define CW_X11_H

#include <X11/Xlib.h>

typedef struct cw_x11_surface {
    Display* dpy;
    Window   win;
    Visual*  visual;
    int      screen;
    int      depth;
} cw_x11_surface;

#endif /* CW_X11_H */
