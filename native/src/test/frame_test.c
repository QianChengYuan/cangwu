#include <stdio.h>
#include <string.h>
#include <windows.h>
#include "cw/abi.h"

static uint64_t g_app = 0;
static volatile LONG g_closed = 0;

static void CW_CALL on_ev(uint64_t app, const cw_event* ev) {
    if (ev->kind == CW_EV_WINDOW_CLOSE) g_closed = 1;
    fprintf(stderr, "ev kind=%u a=%d b=%d\n", ev->kind, ev->a, ev->b);
}

int main(void) {
    cw_window_desc d; memset(&d, 0, sizeof(d));
    d.size = sizeof(d); d.abi_version = CW_ABI_VERSION;
    d.title_utf8 = "frame test"; d.width = 400; d.height = 300; d.resizable = 1;
    cw_status st = cw_app_create(&d, on_ev, &g_app);
    fprintf(stderr, "create st=%d app=%llu\n", st, (unsigned long long)g_app);
    if (st != CW_OK) { char buf[256]; cw_last_error(buf, sizeof(buf)); fprintf(stderr, "error: %s\n", buf); return 2; }
    Sleep(1500);
    cw_frame_desc f; memset(&f, 0, sizeof(f));
    st = cw_frame_acquire(g_app, &f);
    fprintf(stderr, "acquire st=%d slot=%u w=%d h=%d stride=%u px=%p fmt=%u\n",
            st, f.slot, f.width, f.height, f.stride, f.pixels, f.format);
    if (st == CW_OK) {
        uint8_t* p = (uint8_t*)f.pixels;
        for (int y = 0; y < f.height; y++) {
            uint8_t* row = p + (size_t)y * f.stride;
            for (int x = 0; x < f.width; x++) {
                row[x*4+0] = 40; row[x*4+1] = 200; row[x*4+2] = 90; row[x*4+3] = 255;
            }
        }
        st = cw_frame_submit(g_app, f.slot);
        fprintf(stderr, "submit st=%d\n", st);
    }
    Sleep(1500);
    cw_app_post_cmd(g_app, CW_CMD_CLOSE, 0);
    int32_t code = -1;
    st = cw_app_run(g_app, &code);
    fprintf(stderr, "run st=%d code=%d closed=%ld\n", st, code, (long)g_closed);
    cw_app_destroy(g_app);
    fprintf(stderr, "destroyed\n");
    return 0;
}
