/* native/src/test/frame_test_x11.c —— Linux/X11 平台层的 C 级 ABI 自检
 *
 * 不经过仓颉：直接对 libcw.a 调 ABI，覆盖错误码语义与帧槽契约，补上
 * 「仓颉侧跑通」之外的一层回归（对应设计文档 §4.4 与 §7.1 的错误码要求）。
 *
 * 构建：
 *   gcc -O2 -o tmp_linux/frame_test_x11 native/src/test/frame_test_x11.c \
 *       -L native/cffi -lcw -lX11 -lfreetype -lpthread -lm
 * 运行：需可用 DISPLAY（WSLg 默认 :0）。成功退出码 0。
 */
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#include "cw/abi.h"

static int g_ev_count = 0;
static int g_saw_close = 0;
static int g_saw_resize = 0;
static int g_fail = 0;

static void CW_CALL on_ev(uint64_t app, const cw_event* ev)
{
    (void)app;
    g_ev_count++;
    if (ev->kind == CW_EV_WINDOW_CLOSE) g_saw_close = 1;
    if (ev->kind == CW_EV_WINDOW_RESIZE) g_saw_resize = 1;
}

static void check(const char* what, int cond)
{
    if (cond) {
        fprintf(stderr, "[ok]   %s\n", what);
    } else {
        fprintf(stderr, "[FAIL] %s\n", what);
        g_fail = 1;
    }
}

int main(void)
{
    char err[256] = {0};

    check("abi version == 1", cw_abi_version() == 1);

    cw_window_desc d;
    memset(&d, 0, sizeof(d));
    d.size = sizeof(d);
    d.abi_version = CW_ABI_VERSION;
    d.title_utf8 = "frame test x11";
    d.width = 400;
    d.height = 300;
    d.resizable = 1;

    uint64_t app = 0;
    cw_status st = cw_app_create(&d, on_ev, &app);
    cw_last_error(err, sizeof(err));
    fprintf(stderr, "create st=%d app=%llu err='%s'\n", st, (unsigned long long)app, err);
    check("create OK", st == CW_OK && app != 0);
    if (st != CW_OK) return 2;

    /* 单实例约束：RUNNING 期间再建应返回 BUSY */
    uint64_t app2 = 0;
    cw_status st2 = cw_app_create(&d, on_ev, &app2);
    check("second create -> CW_ERR_BUSY", st2 == CW_ERR_BUSY);

    sleep(1);

    cw_frame_desc f;
    memset(&f, 0, sizeof(f));
    f.size = sizeof(f);
    f.abi_version = CW_ABI_VERSION;
    st = cw_frame_acquire(app, &f);
    check("frame acquire OK", st == CW_OK);
    check("frame format BGRA8", f.format == CW_FMT_BGRA8);
    check("frame stride == width*4", f.stride == f.width * 4u);
    check("frame pixels non-null", f.pixels != NULL);
    if (st == CW_OK) {
        check("frame fill_rect OK", cw_frame_fill_rect(app, f.slot, 8, 8, 120, 60, 0xFF2B6CB0u) == CW_OK);
        check("frame text OK", cw_frame_text(app, f.slot, 16, 80, 18, "苍梧 X11", 0xFFF2F5F9u) == CW_OK);
        int32_t w = cw_measure_text("Hello", 16);
        int32_t wcj = cw_measure_text("问候", 16);
        fprintf(stderr, "measure Hello=%d 问候=%d\n", w, wcj);
        check("measure ascii plausible", w >= 20 && w <= 60);
        check("measure cjk plausible", wcj >= 24 && wcj <= 48);
        /* 帧内裁剪（v1.57）：clip 之外不得写入像素 */
        cw_frame_clip(app, f.slot, -1, -1, 0, 0);
        cw_frame_fill_rect(app, f.slot, 0, 0, 20, 20, 0xFF000000u);
        cw_frame_clip(app, f.slot, 0, 0, 4, 4);
        cw_frame_fill_rect(app, f.slot, 0, 0, 20, 20, 0xFFFFFFFFu);
        {
            const uint32_t* px = (const uint32_t*)f.pixels;
            size_t stride4 = (size_t)f.stride / 4u;
            uint32_t inside = px[2 * stride4 + 2];
            uint32_t outside = px[6 * stride4 + 6];
            check("clip inside painted", (inside & 0x00FFFFFFu) == 0x00FFFFFFu);
            check("clip outside untouched", (outside & 0x00FFFFFFu) == 0x000000u);
        }
        cw_frame_clip(app, f.slot, -1, -1, 0, 0);

        check("submit OK", cw_frame_submit(app, f.slot) == CW_OK);
        /* 已提交（state=ready）的槽不能再 release */
        check("release submitted slot -> INVALID", cw_frame_release(app, f.slot) == CW_ERR_INVALID);
        check("submit bad slot -> INVALID", cw_frame_submit(app, 7) == CW_ERR_INVALID);
    }

    float scale = 0.0f;
    check("display_scale OK", cw_display_scale(app, &scale) == CW_OK && scale > 0.0f);
    fprintf(stderr, "scale=%.2f\n", (double)scale);

    /* 剪贴板：先由本进程充当 owner。CI 的 Xvfb 没有剪贴板管理器，
       不能假设系统剪贴板里已经有内容（否则这里会读到空）。 */
    static const char kClip[] = "cangwu-frame-test";
    static const char kClip2[] = "cangwu-set-roundtrip";
    cw_app_post_cmd(app, CW_CMD_CLIPBOARD_SET, (int64_t)(intptr_t)kClip);
    usleep(200 * 1000);

    size_t clen = 0;
    check("clipboard_get(cap=0) OK", cw_clipboard_get(NULL, 0, &clen) == CW_OK);
    check("clipboard length > 0", clen > 0);
    char small[2];
    size_t clen2 = 0;
    if (clen > 2) {
        check("clipboard_get(cap too small) -> BUFFER",
              cw_clipboard_get(small, sizeof(small), &clen2) == CW_ERR_BUFFER);
    }

    /* 回读内容应与本进程设置的 payload 一致（覆盖 owner/requestor 双向交互） */
    char cb[64];
    size_t cb_len = 0;
    memset(cb, 0, sizeof(cb));
    if (cw_clipboard_get(cb, sizeof(cb), &cb_len) == CW_OK) {
        check("clipboard roundtrip matches payload", strcmp(cb, kClip) == 0);
    } else {
        check("clipboard roundtrip matches payload", 0);
    }

    /* 剪贴板写入（cw_clipboard_set）：异步设 owner，回读应与新 payload 一致 */
    check("clipboard_set(new payload) OK", cw_clipboard_set(kClip2, strlen(kClip2)) == CW_OK);
    usleep(200 * 1000);
    char cb2[64];
    size_t cb2_len = 0;
    memset(cb2, 0, sizeof(cb2));
    if (cw_clipboard_get(cb2, sizeof(cb2), &cb2_len) == CW_OK) {
        check("clipboard_set roundtrip matches", strcmp(cb2, kClip2) == 0);
    } else {
        check("clipboard_set roundtrip matches", 0);
    }
    /* 空内容 = 清空剪贴板：不应崩溃，读取返回 OK + 长度 0 */
    check("clipboard_set(empty) OK", cw_clipboard_set("", 0) == CW_OK);
    usleep(150 * 1000);
    size_t cb3_len = 12345;
    check("clipboard_get after clear -> OK", cw_clipboard_get(NULL, 0, &cb3_len) == CW_OK);
    check("clipboard cleared -> length 0", cb3_len == 0);

    /* 输入法内联预编辑开关（默认关闭）：命令应被接受，来回切换不影响后续收尾 */
    check("post_cmd IME_PREEDIT on OK", cw_app_post_cmd(app, CW_CMD_IME_PREEDIT, 1) == CW_OK);
    usleep(80000);
    check("post_cmd IME_PREEDIT off OK", cw_app_post_cmd(app, CW_CMD_IME_PREEDIT, 0) == CW_OK);
    usleep(80000);
    check("post_cmd out of range -> INVALID", cw_app_post_cmd(app, 99, 0) == CW_ERR_INVALID);

    check("post_cmd CLOSE OK", cw_app_post_cmd(app, CW_CMD_CLOSE, 0) == CW_OK);

    int32_t code = -1;
    st = cw_app_run(app, &code);
    check("run returns OK with code 0", st == CW_OK && code == 0);
    check("got WINDOW_CLOSE event", g_saw_close == 1);
    check("got WINDOW_RESIZE event", g_saw_resize == 1);
    fprintf(stderr, "events=%d\n", g_ev_count);

    cw_app_destroy(app);
    check("frame_acquire after destroy -> CLOSED", cw_frame_acquire(app, &f) == CW_ERR_CLOSED);
    check("post after destroy -> CLOSED", cw_app_post_cmd(app, CW_CMD_CLOSE, 0) == CW_ERR_CLOSED);
    check("last_error non-empty", (cw_last_error(err, sizeof(err)), err[0] != '\0'));

    if (g_fail) {
        fprintf(stderr, "frame_test_x11 FAILED\n");
        return 1;
    }
    fprintf(stderr, "frame_test_x11 PASSED\n");
    return 0;
}
