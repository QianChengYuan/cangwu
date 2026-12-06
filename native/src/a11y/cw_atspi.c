/*
 * 苍梧 AT-SPI 无障碍桥（Linux）
 *
 * 目标：把仓颉侧每帧发布的窗口树（cw_uia_publish_*）暴露成 AT-SPI 形态的 D-Bus 对象，
 * 让 `accerciser`、`orca`、`gdbus` 之类的工具能读到「有哪些控件、叫什么、值是什么」。
 *
 * 实现范围（刻意保持最小可用）：
 *   - 对象路径：/org/a11y/atspi/accessible/root 及 /0、/1…… 每个节点一个对象；
 *   - 接口：
 *       org.a11y.atspi.Accessible  GetChildCount / GetChildAtIndex / GetName / GetDescription /
 *                                 GetRoleName / GetRole / GetInterfaces / GetState / Parent
 *       org.a11y.atspi.Socket      Embed（接受注册中心接管，返回 (总线名, 路径)）
 *       org.a11y.atspi.Application GetLocale
 *       org.freedesktop.DBus.Introspectable / Properties
 *   - 总线：优先连 AT-SPI 总线（$AT_SPI_BUS_ADDRESS，或向 org.a11y.Bus 询问地址），
 *           连不上就退到会话总线（此时 accerciser 看不到，但 gdbus 可直接调用，便于自测）；
 *   - 发布：cw_uia_publish_begin 清空、node2 追加、end 提交（不发布事件，见 README 的边界说明）。
 *
 * 线程模型：D-Bus 消息由一个后台线程 dbus_connection_read_write_dispatch 服务；
 * 节点表用一把互斥锁保护，发布时整表替换，D-Bus 线程按索引读取快照。
 */

#include <dbus/dbus.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "cw/abi.h"

#define ATSPI_MAX_NODES 512
#define ATSPI_NAME_MAX 256
#define ATSPI_PATH_ROOT "/org/a11y/atspi/accessible/root"
#define ATSPI_PATH_PREFIX "/org/a11y/atspi/accessible/"

#define ATSPI_BUS_NAME "org.cangwu.a11y"

typedef struct atspi_node {
    int32_t kind;
    int32_t x, y, width, height;
    int32_t state;
    char name[ATSPI_NAME_MAX];
    char value[ATSPI_NAME_MAX];
} atspi_node;

static pthread_mutex_t g_mu = PTHREAD_MUTEX_INITIALIZER;
static atspi_node g_nodes[ATSPI_MAX_NODES];
static int32_t g_count = 0;
static int32_t g_publishing = 0;

static pthread_once_t g_once = PTHREAD_ONCE_INIT;
static DBusConnection* g_conn = NULL;
static pthread_t g_thread;
static int g_thread_started = 0;
static char g_bus_name[128] = ATSPI_BUS_NAME;
static char g_listener[128] = ""; /* Embed 进来的注册中心总线名 */

/* 事件通知：前一步快照用于 diff 出「焦点变化 / 值变化 / 名称变化」，
 * 只在注册中心调用 Registry.RegisterEvent（或 CW_ATSPI_EVENTS=1 自测）时才发信号。 */
static atspi_node g_prev[ATSPI_MAX_NODES];
static int32_t g_prev_count = 0;
static int g_ev_focused = 0;
static int g_ev_value = 0;
static int g_ev_name = 0;

/* ---------------------------------------------------------------- 角色 */

/*
 * 角色编号取 AT-SPI 里常用的几个值（atspi-constants.h）：
 *   LABEL 29、PUSH_BUTTON 43、CHECK_BOX 7、LIST 33、TABLE 65、
 *   TEXT 61、SCROLL_PANE 64、COMBO_BOX 12、PANEL 39、UNKNOWN 0
 */
static uint32_t role_of(int32_t kind)
{
    switch (kind) {
    case 1: return 29;  /* 标签 */
    case 3: return 79;  /* 文本输入框（ATSPI_ROLE_ENTRY） */
    case 4: return 43;  /* 按钮 */
    case 5: return 7;   /* 复选框 */
    case 6: return 33;  /* 列表 */
    case 7: return 61;  /* 多行文本 */
    case 8: return 64;  /* 滚动区域 */
    case 9: return 65;  /* 表格 */
    case 10: return 12; /* 下拉框 */
    default: return 0;
    }
}

static const char* role_name_of(int32_t kind)
{
    switch (kind) {
    case 1: return "label";
    case 3: return "entry text";
    case 4: return "push button";
    case 5: return "check box";
    case 6: return "list";
    case 7: return "text";
    case 8: return "scroll pane";
    case 9: return "table";
    case 10: return "combo box";
    default: return "filler";
    }
}

/* ---------------------------------------------------------- 发布（ABI） */

static void snapshot_clear(void)
{
    pthread_mutex_lock(&g_mu);
    g_count = 0;
    g_publishing = 1;
    pthread_mutex_unlock(&g_mu);
}

static void snapshot_push(int32_t kind, int32_t x, int32_t y, int32_t width, int32_t height,
                          const char* name, const char* value, int32_t state)
{
    pthread_mutex_lock(&g_mu);
    if (g_count < ATSPI_MAX_NODES) {
        atspi_node* n = &g_nodes[g_count++];
        memset(n, 0, sizeof(*n));
        n->kind = kind;
        n->x = x;
        n->y = y;
        n->width = width;
        n->height = height;
        n->state = state;
        if (name) {
            snprintf(n->name, sizeof(n->name), "%s", name);
        }
        if (value) {
            snprintf(n->value, sizeof(n->value), "%s", value);
        }
    }
    pthread_mutex_unlock(&g_mu);
}

/* ------------------------------------------------------------- 内省 XML */

static const char* kIntrospectRoot =
    "<!DOCTYPE node PUBLIC \"-//freedesktop//DTD D-BUS Object Introspection 1.0//EN\"\n"
    " \"http://www.freedesktop.org/standards/dbus/1.0/introspect.dtd\">\n"
    "<node>"
    "  <interface name=\"org.a11y.atspi.Accessible\">"
    "    <method name=\"GetChildCount\"><arg type=\"u\" direction=\"out\"/></method>"
    "    <method name=\"GetChildAtIndex\"><arg type=\"u\" direction=\"in\"/><arg type=\"(so)\" direction=\"out\"/></method>"
    "    <method name=\"GetName\"><arg type=\"s\" direction=\"out\"/></method>"
    "    <method name=\"GetDescription\"><arg type=\"s\" direction=\"out\"/></method>"
    "    <method name=\"GetRoleName\"><arg type=\"s\" direction=\"out\"/></method>"
    "    <method name=\"GetRole\"><arg type=\"u\" direction=\"out\"/></method>"
    "    <method name=\"GetInterfaces\"><arg type=\"as\" direction=\"out\"/></method>"
    "    <method name=\"GetState\"><arg type=\"au\" direction=\"out\"/></method>"
    "    <method name=\"GetParent\"><arg type=\"(so)\" direction=\"out\"/></method>"
    "    <property name=\"Name\" type=\"s\" access=\"read\"/>"
    "  </interface>"
    "  <interface name=\"org.a11y.atspi.Socket\">"
    "    <method name=\"Embed\"><arg type=\"o\" direction=\"in\"/><arg type=\"(so)\" direction=\"out\"/></method>"
    "  </interface>"
    "  <interface name=\"org.a11y.atspi.Registry\">"
    "    <method name=\"RegisterEvent\"><arg type=\"s\" direction=\"in\"/></method>"
    "  </interface>"
    "  <interface name=\"org.a11y.atspi.Application\">"
    "    <method name=\"GetLocale\"><arg type=\"s\" direction=\"out\"/></method>"
    "  </interface>"
    "  <interface name=\"org.freedesktop.DBus.Introspectable\">"
    "    <method name=\"Introspect\"><arg type=\"s\" direction=\"out\"/></method>"
    "  </interface>"
    "</node>";

/* ------------------------------------------------------------ 消息构造 */

static DBusMessage* make_reply_string(DBusMessage* m, const char* s)
{
    DBusMessage* r = dbus_message_new_method_return(m);
    if (!r) return NULL;
    const char* p = s ? s : "";
    dbus_message_append_args(r, DBUS_TYPE_STRING, &p, DBUS_TYPE_INVALID);
    return r;
}

static DBusMessage* make_reply_u32(DBusMessage* m, uint32_t v)
{
    DBusMessage* r = dbus_message_new_method_return(m);
    if (!r) return NULL;
    dbus_message_append_args(r, DBUS_TYPE_UINT32, &v, DBUS_TYPE_INVALID);
    return r;
}

/* (so) —— AT-SPI 的「对象引用」：总线名 + 路径 */
static DBusMessage* make_reply_ref(DBusMessage* m, const char* path)
{
    DBusMessage* r = dbus_message_new_method_return(m);
    if (!r) return NULL;
    const char* bus = g_bus_name;
    DBusMessageIter it, st;
    dbus_message_iter_init_append(r, &it);
    dbus_message_iter_open_container(&it, DBUS_TYPE_STRUCT, NULL, &st);
    dbus_message_iter_append_basic(&st, DBUS_TYPE_STRING, &bus);
    dbus_message_iter_append_basic(&st, DBUS_TYPE_OBJECT_PATH, &path);
    dbus_message_iter_close_container(&it, &st);
    return r;
}

/* ------------------------------------------------------------ 方法分发 */

static int32_t node_index_from_path(const char* path)
{
    if (!path) return -1;
    if (strcmp(path, ATSPI_PATH_ROOT) == 0) return -2;
    size_t n = strlen(ATSPI_PATH_PREFIX);
    if (strncmp(path, ATSPI_PATH_PREFIX, n) != 0) return -1;
    const char* tail = path + n;
    if (*tail == '\0') return -1;
    char* end = NULL;
    long idx = strtol(tail, &end, 10);
    if (!end || *end != '\0') return -1;
    if (idx < 0 || idx >= ATSPI_MAX_NODES) return -1;
    return (int32_t)idx;
}

static void snapshot_of(int32_t idx, atspi_node* out)
{
    pthread_mutex_lock(&g_mu);
    if (idx >= g_count) {
        memset(out, 0, sizeof(*out));
    } else {
        *out = g_nodes[idx];
    }
    pthread_mutex_unlock(&g_mu);
}

static DBusHandlerResult handle_method(DBusConnection* conn, DBusMessage* m, const char* path)
{
    const char* iface = dbus_message_get_interface(m);
    const char* member = dbus_message_get_member(m);
    if (!iface || !member) return DBUS_HANDLER_RESULT_NOT_YET_HANDLED;

    DBusMessage* reply = NULL;
    int32_t idx = node_index_from_path(path);
    if (idx == -1) return DBUS_HANDLER_RESULT_NOT_YET_HANDLED;

    if (strcmp(iface, "org.freedesktop.DBus.Introspectable") == 0 &&
        strcmp(member, "Introspect") == 0) {
        reply = make_reply_string(m, kIntrospectRoot);
    } else if (strcmp(iface, "org.a11y.atspi.Accessible") == 0) {
        if (strcmp(member, "GetName") == 0) {
            atspi_node n;
            snapshot_of(idx == -2 ? 0 : idx, &n);
            if (idx == -2) {
                reply = make_reply_string(m, "苍梧应用");
            } else {
                reply = make_reply_string(m, n.name);
            }
        } else if (strcmp(member, "GetDescription") == 0) {
            atspi_node n;
            snapshot_of(idx, &n);
            reply = make_reply_string(m, idx == -2 ? "cangwu window" : n.value);
        } else if (strcmp(member, "GetRoleName") == 0) {
            atspi_node n;
            snapshot_of(idx, &n);
            reply = make_reply_string(m, idx == -2 ? "application" : role_name_of(n.kind));
        } else if (strcmp(member, "GetRole") == 0) {
            atspi_node n;
            snapshot_of(idx, &n);
            reply = make_reply_u32(m, idx == -2 ? 75u : role_of(n.kind));
        } else if (strcmp(member, "GetChildCount") == 0) {
            uint32_t cnt = 0;
            if (idx == -2) {
                pthread_mutex_lock(&g_mu);
                cnt = (uint32_t)g_count;
                pthread_mutex_unlock(&g_mu);
            }
            reply = make_reply_u32(m, cnt);
        } else if (strcmp(member, "GetChildAtIndex") == 0) {
            uint32_t want = 0;
            if (dbus_message_get_args(m, NULL, DBUS_TYPE_UINT32, &want, DBUS_TYPE_INVALID)) {
                char child[128];
                snprintf(child, sizeof(child), "%s%u", ATSPI_PATH_PREFIX, want);
                reply = make_reply_ref(m, child);
            } else {
                reply = dbus_message_new_error(m, DBUS_ERROR_INVALID_ARGS, "expected uint32");
            }
        } else if (strcmp(member, "GetInterfaces") == 0 || strcmp(member, "GetState") == 0) {
            DBusMessage* r = dbus_message_new_method_return(m);
            if (r) {
                DBusMessageIter it, arr;
                dbus_message_iter_init_append(r, &it);
                if (strcmp(member, "GetInterfaces") == 0) {
                    dbus_message_iter_open_container(&it, DBUS_TYPE_ARRAY, "s", &arr);
                    const char* v = "org.a11y.atspi.Accessible";
                    dbus_message_iter_append_basic(&arr, DBUS_TYPE_STRING, &v);
                    dbus_message_iter_close_container(&it, &arr);
                } else {
                    dbus_message_iter_open_container(&it, DBUS_TYPE_ARRAY, "u", &arr);
                    dbus_message_iter_close_container(&it, &arr);
                }
                reply = r;
            }
        } else if (strcmp(member, "GetParent") == 0) {
            reply = make_reply_ref(m, ATSPI_PATH_ROOT);
        } else if (strcmp(member, "GetValue") == 0) {
            atspi_node n;
            snapshot_of(idx, &n);
            reply = make_reply_string(m, n.value);
        }
    } else if (strcmp(iface, "org.a11y.atspi.Socket") == 0 && strcmp(member, "Embed") == 0) {
        const char* p = NULL;
        if (dbus_message_get_args(m, NULL, DBUS_TYPE_OBJECT_PATH, &p, DBUS_TYPE_INVALID)) {
            pthread_mutex_lock(&g_mu);
            snprintf(g_listener, sizeof(g_listener), "%s",
                     dbus_message_get_sender(m) ? dbus_message_get_sender(m) : "");
            pthread_mutex_unlock(&g_mu);
            reply = make_reply_ref(m, ATSPI_PATH_ROOT);
        } else {
            reply = dbus_message_new_error(m, DBUS_ERROR_INVALID_ARGS, "expected object path");
        }
    } else if (strcmp(iface, "org.a11y.atspi.Registry") == 0 &&
               strcmp(member, "RegisterEvent") == 0) {
        const char* ev = NULL;
        if (dbus_message_get_args(m, NULL, DBUS_TYPE_STRING, &ev, DBUS_TYPE_INVALID) && ev) {
            pthread_mutex_lock(&g_mu);
            if (strstr(ev, "property-change:focused") != NULL) {
                g_ev_focused = 1;
            }
            if (strstr(ev, "property-change:accessible-value") != NULL) {
                g_ev_value = 1;
            }
            if (strstr(ev, "property-change:accessible-name") != NULL) {
                g_ev_name = 1;
            }
            pthread_mutex_unlock(&g_mu);
        }
        reply = dbus_message_new_method_return(m);
    } else if (strcmp(iface, "org.a11y.atspi.Application") == 0 && strcmp(member, "GetLocale") == 0) {
        reply = make_reply_string(m, "zh_CN.UTF-8");
    } else if (strcmp(iface, "org.freedesktop.DBus.Properties") == 0 &&
               strcmp(member, "Get") == 0) {
        reply = make_reply_string(m, "");
    }

    if (!reply) {
        reply = dbus_message_new_error(m, DBUS_ERROR_NOT_SUPPORTED, "unsupported method");
    }
    dbus_connection_send(conn, reply, NULL);
    dbus_connection_flush(conn);
    dbus_message_unref(reply);
    return DBUS_HANDLER_RESULT_HANDLED;
}

static DBusHandlerResult object_handler(DBusConnection* conn, DBusMessage* m, void* user)
{
    (void)user;
    const char* path = dbus_message_get_path(m);
    if (dbus_message_get_type(m) != DBUS_MESSAGE_TYPE_METHOD_CALL) {
        return DBUS_HANDLER_RESULT_NOT_YET_HANDLED;
    }
    return handle_method(conn, m, path);
}

static const DBusObjectPathVTable k_vtable = {
    .message_function = object_handler,
};

/* --------------------------------------------------------------- 连接 */

static void* dbus_loop(void* arg)
{
    (void)arg;
    while (g_conn) {
        if (!dbus_connection_read_write_dispatch(g_conn, 100)) {
            break;
        }
    }
    return NULL;
}

/* 从 org.a11y.Bus 拿 AT-SPI 总线地址；拿不到返回 NULL（调用方 malloc 的字符串需 free） */
static char* query_atspi_bus_address(void)
{
    DBusError err;
    dbus_error_init(&err);
    DBusConnection* c = dbus_bus_get(DBUS_BUS_SESSION, &err);
    if (!c) {
        dbus_error_free(&err);
        return NULL;
    }
    DBusMessage* m = dbus_message_new_method_call("org.a11y.Bus", "/org/a11y/bus",
                                                 "org.a11y.Bus", "GetAddress");
    char* addr = NULL;
    if (m) {
        DBusMessage* r = dbus_connection_send_with_reply_and_block(c, m, 500, &err);
        dbus_message_unref(m);
        if (r) {
            const char* s = NULL;
            if (dbus_message_get_args(r, NULL, DBUS_TYPE_STRING, &s, DBUS_TYPE_INVALID) && s) {
                addr = strdup(s);
            }
            dbus_message_unref(r);
        }
    }
    dbus_error_free(&err);
    return addr;
}

static void register_paths(DBusConnection* conn)
{
    if (!dbus_connection_register_object_path(conn, ATSPI_PATH_ROOT, &k_vtable, NULL)) {
        fprintf(stderr, "[cw-atspi] register %s failed\n", ATSPI_PATH_ROOT);
        return;
    }
    char buf[128];
    for (int32_t i = 0; i < ATSPI_MAX_NODES; i++) {
        snprintf(buf, sizeof(buf), "%s%d", ATSPI_PATH_PREFIX, i);
        dbus_connection_register_object_path(conn, buf, &k_vtable, NULL);
    }
}

static void connect_bus(void)
{
    dbus_threads_init_default(); /* 发布线程与 D-Bus 服务线程并发访问连接，必须先初始化线程支持 */
    if (getenv("CW_ATSPI_EVENTS") != NULL) {
        /* 自测用：不经注册中心，直接打开三类事件 */
        g_ev_focused = 1;
        g_ev_value = 1;
        g_ev_name = 1;
    }
    const char* env = getenv("AT_SPI_BUS_ADDRESS");
    const char* force = getenv("CW_ATSPI_BUS");   /* 自测用：设为 session 就只用会话总线 */
    char* queried = NULL;
    const char* addr = (force && strcmp(force, "session") == 0) ? NULL : env;
    if (!addr || !*addr) {
        if (!force || strcmp(force, "session") != 0) {
            queried = query_atspi_bus_address();
            addr = queried;
        }
    }

    if (addr && *addr) {
        DBusError err;
        dbus_error_init(&err);
        g_conn = dbus_connection_open_private(addr, &err);
        if (g_conn && dbus_bus_register(g_conn, &err)) {
            snprintf(g_bus_name, sizeof(g_bus_name), "org.cangwu.a11y.p%d", (int)getpid());
            dbus_bus_request_name(g_conn, g_bus_name, DBUS_NAME_FLAG_DO_NOT_QUEUE, NULL);
            fprintf(stderr, "[cw-atspi] connected to AT-SPI bus at %s as %s\n", addr, g_bus_name);
        } else {
            if (g_conn) {
                dbus_connection_close(g_conn);
                g_conn = NULL;
            }
            dbus_error_free(&err);
        }
    }
    free(queried);

    if (!g_conn) {
        DBusError err;
        dbus_error_init(&err);
        g_conn = dbus_bus_get_private(DBUS_BUS_SESSION, &err);
        if (g_conn) {
            dbus_connection_set_exit_on_disconnect(g_conn, FALSE);
            dbus_bus_request_name(g_conn, ATSPI_BUS_NAME, DBUS_NAME_FLAG_DO_NOT_QUEUE, NULL);
            snprintf(g_bus_name, sizeof(g_bus_name), "%s", ATSPI_BUS_NAME);
            fprintf(stderr, "[cw-atspi] connected to session bus as %s\n", g_bus_name);
        } else {
            fprintf(stderr, "[cw-atspi] no D-Bus available: %s\n",
                    err.message ? err.message : "(unknown)");
            dbus_error_free(&err);
            return;
        }
        dbus_error_free(&err);
    }

    dbus_connection_set_exit_on_disconnect(g_conn, FALSE);
    register_paths(g_conn);

    if (pthread_create(&g_thread, NULL, dbus_loop, NULL) == 0) {
        g_thread_started = 1;
    }
}

static void ensure_connected(void)
{
    pthread_once(&g_once, connect_bus);
}

/* ------------------------------------------------------------- 导出 ABI */

CW_API void CW_CALL cw_uia_publish_begin(void)
{
    ensure_connected();
    snapshot_clear();
}

CW_API void CW_CALL cw_uia_publish_node2(int32_t kind, int32_t x, int32_t y, int32_t width,
                                         int32_t height, const char* name, const char* value,
                                         int32_t state)
{
    snapshot_push(kind, x, y, width, height, name, value, state);
}

CW_API void CW_CALL cw_uia_publish_node(int32_t kind, int32_t x, int32_t y, int32_t width,
                                        int32_t height, const char* name, int32_t state)
{
    snapshot_push(kind, x, y, width, height, name, NULL, state);
}

/* 事件信号：at-spi2 约定 org.a11y.atspi.Event.Object / PropertyChange，
 * 签名 siiv(so)：detail1、detail2、detail3、any_data（变体）、源 (总线名, 路径)。 */
static void node_path(int32_t idx, char* out, size_t cap)
{
    snprintf(out, cap, ATSPI_PATH_PREFIX "%d", idx);
}

static void emit_property_change(int32_t idx, const char* detail, int is_bool, int bval,
                                 const char* sval)
{
    if (!g_conn) {
        return;
    }
    char path[160];
    node_path(idx, path, sizeof(path));
    DBusMessage* msg = dbus_message_new_signal(path, "org.a11y.atspi.Event.Object",
                                               "PropertyChange");
    if (!msg) {
        return;
    }
    DBusMessageIter it, sub, st;
    dbus_message_iter_init_append(msg, &it);
    const char* d = detail;
    int32_t zero = 0;
    dbus_message_iter_append_basic(&it, DBUS_TYPE_STRING, &d);
    dbus_message_iter_append_basic(&it, DBUS_TYPE_INT32, &zero);
    dbus_message_iter_append_basic(&it, DBUS_TYPE_INT32, &zero);
    if (is_bool) {
        dbus_bool_t b = bval ? TRUE : FALSE;
        dbus_message_iter_open_container(&it, DBUS_TYPE_VARIANT, "b", &sub);
        dbus_message_iter_append_basic(&sub, DBUS_TYPE_BOOLEAN, &b);
    } else {
        const char* sv = sval ? sval : "";
        dbus_message_iter_open_container(&it, DBUS_TYPE_VARIANT, "s", &sub);
        dbus_message_iter_append_basic(&sub, DBUS_TYPE_STRING, &sv);
    }
    dbus_message_iter_close_container(&it, &sub);
    dbus_message_iter_open_container(&it, DBUS_TYPE_STRUCT, NULL, &st);
    const char* sender = dbus_bus_get_unique_name(g_conn);
    const char* sp = sender ? sender : "";
    /* 注意：STRING/OBJECT_PATH 的 append_basic 要的是 char**（指向指针的指针），不是 char* */
    const char* pth = path;
    dbus_message_iter_append_basic(&st, DBUS_TYPE_STRING, &sp);
    dbus_message_iter_append_basic(&st, DBUS_TYPE_OBJECT_PATH, &pth);
    dbus_message_iter_close_container(&it, &st);
    dbus_connection_send(g_conn, msg, NULL);
    dbus_connection_flush(g_conn);
    dbus_message_unref(msg);
}

typedef struct a11y_ev {
    int32_t idx;
    int kind; /* 0 焦点进入 1 焦点离开 2 值变化 3 名称变化 */
    char text[ATSPI_NAME_MAX];
} a11y_ev;

CW_API void CW_CALL cw_uia_publish_end(void)
{
    a11y_ev evs[32];
    int nev = 0;
    int32_t old_focus = -1;
    int32_t new_focus = -1;
    int32_t i;

    pthread_mutex_lock(&g_mu);
    g_publishing = 0;
    for (i = 0; i < g_count; i++) {
        if ((g_nodes[i].state & 2) != 0) {
            new_focus = i;
            break;
        }
    }
    for (i = 0; i < g_prev_count; i++) {
        if ((g_prev[i].state & 2) != 0) {
            old_focus = i;
            break;
        }
    }
    if (g_ev_focused != 0 && new_focus != old_focus) {
        if (old_focus >= 0 && nev < 32) {
            evs[nev].idx = old_focus;
            evs[nev].kind = 1;
            nev++;
        }
        if (new_focus >= 0 && nev < 32) {
            evs[nev].idx = new_focus;
            evs[nev].kind = 0;
            nev++;
        }
    }
    for (i = 0; i < g_count && i < g_prev_count && nev < 32; i++) {
        if (g_nodes[i].kind != g_prev[i].kind) {
            continue;
        }
        if (g_ev_value != 0 && strcmp(g_nodes[i].value, g_prev[i].value) != 0) {
            evs[nev].idx = i;
            evs[nev].kind = 2;
            snprintf(evs[nev].text, sizeof(evs[nev].text), "%s", g_nodes[i].value);
            nev++;
        } else if (g_ev_name != 0 && strcmp(g_nodes[i].name, g_prev[i].name) != 0) {
            evs[nev].idx = i;
            evs[nev].kind = 3;
            snprintf(evs[nev].text, sizeof(evs[nev].text), "%s", g_nodes[i].name);
            nev++;
        }
    }
    if (g_count > 0) {
        memcpy(g_prev, g_nodes, sizeof(atspi_node) * (size_t)g_count);
    }
    g_prev_count = g_count;
    pthread_mutex_unlock(&g_mu);

    if (getenv("CW_DEBUG_ATSPI") != NULL) {
        fprintf(stderr, "[cw-atspi] publish end count=%d prev=%d nev=%d focused(new=%d old=%d) conn=%p\n",
                (int)g_count, (int)g_prev_count, nev, (int)new_focus, (int)old_focus, (void*)g_conn);
    }
    for (i = 0; i < nev; i++) {
        if (evs[i].kind == 0) {
            emit_property_change(evs[i].idx, "focused", 1, 1, NULL);
        } else if (evs[i].kind == 1) {
            emit_property_change(evs[i].idx, "focused", 1, 0, NULL);
        } else if (evs[i].kind == 2) {
            emit_property_change(evs[i].idx, "accessible-value", 0, 0, evs[i].text);
        } else {
            emit_property_change(evs[i].idx, "accessible-name", 0, 0, evs[i].text);
        }
    }
}

/* 供自测/诊断：当前已发布的节点数（未在 abi.h 导出，仅 C 层测试可用） */
int cw_atspi_node_count(void)
{
    pthread_mutex_lock(&g_mu);
    int32_t n = g_count;
    pthread_mutex_unlock(&g_mu);
    return (int)n;
}
