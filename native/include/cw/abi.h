/* native/include/cw/abi.h — 苍梧 C ABI v1
 *
 * 这是框架唯一的对外 C 头文件（设计文档 §4.4 / §5.7）。规则：
 *   - 所有跨 ABI 结构体是扁平 POD，不使用 union，字段顺序与宽度就是 ABI；
 *   - C 侧只保存 uint64 token，不保存任何仓颉传入的指针；
 *   - 回调只在 cw_app_run 所在的 C UI 线程上同步执行，参数仅在调用期间有效。
 *
 * 布局约束（1.2.0 实测，x86_64）：
 *   cw_event       56B  size / kind / ts_ns / window / a b c d / fx fy / flags / reserved
 *   cw_window_desc 32B  size / abi_version / title_utf8 / width height / resizable / reserved
 *   cw_frame_desc  48B  size / abi_version / slot / width height / stride / format / pixels / reserved
 */
#ifndef CW_ABI_H
#define CW_ABI_H

#include <stdint.h>
#include <stddef.h>

#if defined(_WIN32)
#  if defined(CW_BUILD_DLL)
#    define CW_API __declspec(dllexport)
#  else
#    define CW_API                    /* 静态库/可执行文件内部链接，不额外导出符号 */
#  endif
#  define CW_CALL __cdecl            /* x64 只有一种调用约定；x86 下与 cdecl 对齐（文档 §7.3 已注明非 stdcall） */
#else
#  define CW_API __attribute__((visibility("default")))
#  define CW_CALL
#endif

#define CW_ABI_VERSION 1u

typedef int32_t cw_status;
enum {
    CW_OK               = 0,
    CW_ERR_INVALID      = -1,
    CW_ERR_UNSUPPORTED  = -2,
    CW_ERR_PLATFORM     = -3,
    CW_ERR_NOMEM        = -4,
    CW_ERR_CLOSED       = -5,   /* 应用已销毁/已关闭，或单实例忙 */
    CW_ERR_THREAD       = -6,   /* 在错误线程调用 / 从回调内 destroy */
    CW_ERR_TIMEOUT      = -7,
    CW_ERR_BUSY         = -8,   /* 资源忙（如 create 时已有实例运行） */
    CW_ERR_QUEUE_FULL   = -9,   /* 事件队列满（背压，见 §4.4） */
    CW_ERR_BUFFER       = -10   /* 输出缓冲区不足；*out_len 给出所需长度 */
};

/* 事件：扁平定长 POD。size 由发送方填 sizeof(cw_event)，接收方校验；
 * a/b/c/d 与 fx/fy 的语义由 kind 决定（见 §4.4 事件表）。 */
typedef struct cw_event {
    uint32_t size;        /* = sizeof(cw_event)；小于该值的输入被拒绝 */
    uint32_t kind;        /* CW_EV_* */
    uint64_t ts_ns;       /* 单调时钟 */
    uint64_t window;      /* 窗口 token */
    int32_t  a, b, c, d;  /* 语义由 kind 决定 */
    float    fx, fy;      /* 逻辑像素（DIP），KEY/TEXT/RESIZE/DPI 另有约定 */
    uint32_t flags;       /* 修饰键 / 按钮位 */
    uint32_t reserved;
} cw_event;

enum {
    CW_EV_NONE = 0, CW_EV_WINDOW_CLOSE = 1, CW_EV_WINDOW_RESIZE = 2, CW_EV_WINDOW_FOCUS = 3,
    CW_EV_POINTER_MOVE = 10, CW_EV_POINTER_BUTTON = 11, CW_EV_POINTER_WHEEL = 12,
    CW_EV_POINTER_BUTTON_UP = 13,
    CW_EV_KEY = 20, CW_EV_TEXT = 21, CW_EV_IME_PREEDIT = 22, CW_EV_KEY_UP = 23,
    CW_EV_REDRAW = 24,      /* 仓颉侧请求重绘（App.requestRedraw 投递，C 不产生） */
    CW_EV_DPI = 30, CW_EV_QUIT = 99
};

/* 指针按钮位（cw_event.flags 低 8 位；WHEEL 事件用 cw_event.c 承载 delta/120） */
#define CW_BTN_LEFT   0x1
#define CW_BTN_MIDDLE 0x2
#define CW_BTN_RIGHT  0x4
/* 键盘修饰键位（cw_event.flags 低 3 位，KEY/KEY_UP 事件） */
#define CW_MOD_SHIFT   0x1
#define CW_MOD_CONTROL 0x2
#define CW_MOD_ALT     0x4

typedef struct cw_window_desc {
    uint32_t size, abi_version;
    const char* title_utf8;   /* 仅调用期间有效 */
    int32_t width, height;    /* 逻辑像素（DIP） */
    uint32_t resizable;
    uint32_t reserved;
} cw_window_desc;

/* 帧槽：C 拥有像素内存，借给仓颉光栅线程写；提交后由 C UI 线程 present。
 * MVP 已启用（§4.4），ABI 不变。frame_acquire 成功即把 slot 置为 busy；
 * 写完必须且只能 submit 或 release 一次。 */
typedef struct cw_frame_desc {
    uint32_t size, abi_version;
    uint32_t slot;
    int32_t  width, height;   /* 物理像素 */
    uint32_t stride;
    uint32_t format;          /* CW_FMT_* */
    void*    pixels;          /* C 拥有；写完必须 frame_submit 或 frame_release */
    uint32_t reserved;
} cw_frame_desc;

enum { CW_CMD_SET_TITLE = 1, CW_CMD_INVALIDATE = 2, CW_CMD_CLOSE = 3,
       CW_CMD_SET_CURSOR = 4, CW_CMD_CLIPBOARD_SET = 5,
       /* 输入法内联预编辑开关，arg: 1 = 开启，0 = 关闭（默认）。
        * 关闭时中文等组合输入仍可正常上屏（走 CW_EV_TEXT），候选窗由输入法自己绘制；
        * 开启后平台层把预编辑串经 CW_EV_IME_PREEDIT 上报，交由界面内联显示。 */
       CW_CMD_IME_PREEDIT = 6 };

enum { CW_FMT_BGRA8 = 0, CW_FMT_RGBA8 = 1 };

/* 回调在 C UI 线程上同步执行；参数仅在调用期间有效 */
typedef void (CW_CALL *cw_event_fn)(uint64_t app, const cw_event* ev);

CW_API uint32_t  CW_CALL cw_abi_version(void);
CW_API cw_status CW_CALL cw_app_create(const cw_window_desc* d, cw_event_fn cb, uint64_t* out_app);
CW_API cw_status CW_CALL cw_app_run(uint64_t app, int32_t* out_exit);      /* 阻塞至退出 */
CW_API cw_status CW_CALL cw_app_post(uint64_t app, const cw_event* ev);    /* 任意线程 */
CW_API cw_status CW_CALL cw_app_post_cmd(uint64_t app, uint32_t cmd, int64_t arg); /* 任意线程 */
CW_API cw_status CW_CALL cw_frame_acquire(uint64_t app, cw_frame_desc* out);       /* MVP 已启用 */
CW_API cw_status CW_CALL cw_frame_submit(uint64_t app, uint32_t slot);

/* 脏区提交（v1 扩展）：仅当 dirty 区域小于整帧时由 present 裁剪。
 * 未实现的后端可回退为 cw_frame_submit。坐标/尺寸均为物理像素。 */
cw_status CW_CALL cw_frame_submit_rect(uint64_t app, uint32_t slot,
                                       int32_t dx, int32_t dy,
                                       int32_t dw, int32_t dh);
CW_API cw_status CW_CALL cw_frame_release(uint64_t app, uint32_t slot);
/* 文本光栅（MVP 占位）：画到已 acquire 的帧槽；只有 acquire 持有者可在 submit 前调用。
 * (x,y) 帧内物理像素；px 字号（物理像素）；color 0xRRGGBB。 */
CW_API cw_status CW_CALL cw_frame_fill_rect(uint64_t app, uint32_t slot, int32_t x, int32_t y, int32_t w, int32_t h, uint32_t color);
/* 文本度量：返回 utf8 在 px 像素字号下的**物理像素**宽度（GDI GetTextExtentPoint32W）。
 * 只读、线程安全；px<=0 或空串返回 0。用于布局/光标定位，避免按 1em 估算。 */
CW_API int32_t CW_CALL cw_measure_text(const char* utf8, int32_t px);

CW_API cw_status CW_CALL cw_frame_text(uint64_t app, uint32_t slot,
                                       int32_t x, int32_t y, int32_t px,
                                       const char* utf8, uint32_t color);
/* 帧内裁剪（v1.57）：后续 cw_frame_fill_rect / cw_frame_text 被裁到该矩形（物理像素）；
 * w<=0 或 h<=0 表示清除裁剪。每次 acquire 后自动清除。
 * 仅 cpu 后端（Win32 的 cw_render_cpu / Linux 的 cw_render_cpu_x11）生效，skia 后端忽略。 */
CW_API cw_status CW_CALL cw_frame_clip(uint64_t app, uint32_t slot,
                                       int32_t x, int32_t y, int32_t w, int32_t h);
CW_API cw_status CW_CALL cw_display_scale(uint64_t app, float* out_scale);         /* 不影响性能 */
/* 剪贴板（仅回调内）：cap=0 时只写 *out_len 所需长度并返回 OK；cap 不足返回 CW_ERR_BUFFER 并写 *out_len */
CW_API cw_status CW_CALL cw_clipboard_get(char* buf, size_t cap, size_t* out_len);
/* 剪贴板写入（UTF-8，len 为字节数，传 0 时按 NUL 结尾计算；空内容等价于清空）。
 * 可在任意线程调用。X11 需要 UI 线程才能成为 selection owner，因此内部会把内容暂存
 * 并投递命令：返回 CW_OK 表示已排入队列，实际生效在下一轮事件分发（异步）；
 * Win32 直接在本线程写系统剪贴板。 */
CW_API cw_status CW_CALL cw_clipboard_set(const char* utf8, size_t len);
CW_API void      CW_CALL cw_app_destroy(uint64_t app);
CW_API cw_status CW_CALL cw_last_error(char* buf, size_t cap);

/* ---- 无障碍（MSAA/UIA 桥） ----
 * 仓颉侧在布局完成后发布控件快照（只读，C 侧 strdup 拷贝）。
 * kind: 0=文本 1=按钮 2=容器 3=输入框 4=复选框 5=滑块；name 为 UTF-8。
 * 仅当 cw_uia.dll 存在时生效；缺失时静默降级（不影响渲染/输入）。 */
CW_API void CW_CALL cw_uia_publish_begin(void);
CW_API void CW_CALL cw_uia_publish_node(int32_t kind, int32_t x, int32_t y,
                                        int32_t width, int32_t height, const char* name,
                                        int32_t state);
/* 带值的节点发布：name 是控件名（不含值），value 是当前值（输入框文本/滑块百分比/列表摘要），
 * 由 UIA 侧走 ValuePattern 暴露；state 仍为 0/1 用于复选框勾选态。
 * 旧接口 cw_uia_publish_node 等价于 value=NULL，保留以兼容。 */
CW_API void CW_CALL cw_uia_publish_node2(int32_t kind, int32_t x, int32_t y,
                                         int32_t width, int32_t height, const char* name,
                                         const char* value, int32_t state);
CW_API void CW_CALL cw_uia_publish_end(void);

/* C11 静态断言：布局一旦漂移立即编译失败（而非运行期踩内存） */
#if defined(__STDC_VERSION__) && __STDC_VERSION__ >= 201112L
_Static_assert(sizeof(cw_event) == 56, "cw_event size changed");
_Static_assert(offsetof(cw_event, kind) == 4,  "cw_event.kind offset");
_Static_assert(offsetof(cw_event, ts_ns) == 8, "cw_event.ts_ns offset");
_Static_assert(offsetof(cw_event, a) == 24,    "cw_event.a offset");
_Static_assert(offsetof(cw_event, fx) == 40,   "cw_event.fx offset");
_Static_assert(offsetof(cw_event, flags) == 48, "cw_event.flags offset");
_Static_assert(sizeof(cw_window_desc) == 32, "cw_window_desc size changed");
_Static_assert(offsetof(cw_window_desc, title_utf8) == 8, "cw_window_desc.title offset");
_Static_assert(sizeof(cw_frame_desc) == 48, "cw_frame_desc size changed");
_Static_assert(offsetof(cw_frame_desc, width) == 12, "cw_frame_desc.width offset");
_Static_assert(offsetof(cw_frame_desc, pixels) == 32, "cw_frame_desc.pixels offset");
#endif

#endif /* CW_ABI_H */





