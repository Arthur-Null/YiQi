// C1, C2, C3, C5, C6, C7: Linux 设置窗口与系统托盘（StatusNotifierItem + DBusMenu）。
// 设置窗口是 WebKitGTK 承载的共享设置页 desktop-ui（ADR-001，契约见 desktop-ui/BRIDGE.md），
// 页面动作原样转给 yiqi 守护进程（本地 socket，一行一个 JSON），守护进程回的快照再交给 window.yiqiRender。
// JSON 一律用 WebKitGTK 自带的 JavaScriptCore 解析与序列化，不手工拼接或用 strstr 查找。
#define _POSIX_C_SOURCE 200809L
#include <gtk/gtk.h>
#include <gio/gio.h>
#include <webkit2/webkit2.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <sys/un.h>
#include <unistd.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define WINDOW_WIDTH 560
#define DEFAULT_HEIGHT 640
#define MIN_HEIGHT 200
#define RPC_MAX (4 * 1024 * 1024)

static GtkApplication *g_app = NULL;
static GtkWidget *g_win = NULL;
static WebKitWebView *g_view = NULL;
static JSCContext *g_jsc = NULL;
static gboolean g_tray_mode = FALSE;
static gboolean g_page_ready = FALSE;
static int g_content_height = 0; // 页面内容高度（CSS 像素）
static double g_zoom = 1.0;       // 1 个 CSS 像素对应多少 GTK 逻辑像素（系统放大 / DPI 缩放时大于 1）
static guint g_poll_tick = 0;

// 页面上已经渲染过的字段（key → JSON 文本），只把变化的字段发给页面，避免覆盖用户正在看的本地提示。
static GHashTable *g_rendered = NULL;
static char *g_theme = NULL; // "light" / "dark" / ""

// 托盘菜单用到的少量状态
static char *g_scheme = NULL;
static char *g_update_version = NULL;
static char *g_hotkey_label = NULL;

static GDBusConnection *g_bus = NULL;
static guint32 g_menu_rev = 1;

// 隔空传送：原生拖放拿到的文件 URI（页面只能拿到不带路径的 File 对象），以及已经通知过的「文件已保存」序号
// 只在「拖到本窗口并松手」后的几秒内有效，被页面取用一次即清空；拖走或取消拖动时立即清除。
static char **g_drop_uris = NULL;
static gint64 g_drop_at = 0;
static gboolean g_drop_released = FALSE;
static guint g_drop_clear_id = 0;
// 设置页入口 URI：只允许加载它本身（可带 # / ?），其余导航一律拦截
static char *g_ui_uri = NULL;
static gint64 g_notice_seq = -1;

static void open_settings_window(void);
static void emit_menu_updated(void);

// ---------- JSON（JavaScriptCore） ----------

static JSCValue *json_parse(const char *text) {
    if (!text || !*text) return NULL;
    JSCValue *v = jsc_value_new_from_json(g_jsc, text);
    if (jsc_context_get_exception(g_jsc)) jsc_context_clear_exception(g_jsc);
    if (v && !jsc_value_is_object(v)) {
        g_object_unref(v);
        return NULL;
    }
    return v;
}

static JSCValue *json_prop(JSCValue *obj, const char *key) {
    JSCValue *v = jsc_value_object_get_property(obj, key);
    if (v && (jsc_value_is_undefined(v) || jsc_value_is_null(v))) {
        g_object_unref(v);
        return NULL;
    }
    return v;
}

static char *json_str(JSCValue *obj, const char *key) {
    JSCValue *v = json_prop(obj, key);
    char *s = (v && jsc_value_is_string(v)) ? jsc_value_to_string(v) : g_strdup("");
    if (v) g_object_unref(v);
    return s;
}

static double json_num(JSCValue *obj, const char *key) {
    JSCValue *v = json_prop(obj, key);
    double d = (v && jsc_value_is_number(v)) ? jsc_value_to_double(v) : 0;
    if (v) g_object_unref(v);
    return d;
}

// 把一个字符串安全地编码成 JSON 字符串字面量
static char *json_quote(const char *s) {
    JSCValue *v = jsc_value_new_string(g_jsc, s ? s : "");
    char *out = jsc_value_to_json(v, 0);
    g_object_unref(v);
    return out;
}

static gboolean set_str(char **slot, const char *value) {
    if (g_strcmp0(*slot, value) == 0) return FALSE;
    g_free(*slot);
    *slot = g_strdup(value);
    return TRUE;
}

// ---------- 与守护进程通信 ----------

static void get_socket_path(char *buf, size_t len) {
    const char *xdg = g_getenv("XDG_RUNTIME_DIR");
    if (xdg && *xdg) snprintf(buf, len, "%s/yiqi.sock", xdg);
    else snprintf(buf, len, "%s/yiqi.sock", g_get_tmp_dir());
}

// 发一行请求，返回守护进程回的一行 JSON（调用方 g_free），失败返回 NULL。
static char *rpc_call(const char *req_json) {
    char path[108];
    get_socket_path(path, sizeof(path));
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return NULL;

    struct timeval tv = { .tv_sec = 3, .tv_usec = 0 };
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    snprintf(addr.sun_path, sizeof(addr.sun_path), "%s", path);
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        close(fd);
        return NULL;
    }

    size_t n = strlen(req_json);
    if (write(fd, req_json, n) != (ssize_t)n || write(fd, "\n", 1) != 1) {
        close(fd);
        return NULL;
    }

    GString *buf = g_string_sized_new(4096);
    char chunk[4096];
    for (;;) {
        ssize_t r = read(fd, chunk, sizeof(chunk));
        if (r <= 0) break;
        g_string_append_len(buf, chunk, r);
        if (memchr(chunk, '\n', (size_t)r) || buf->len > RPC_MAX) break;
    }
    close(fd);
    char *nl = memchr(buf->str, '\n', buf->len);
    if (nl) g_string_truncate(buf, (gsize)(nl - buf->str));
    if (buf->len == 0) {
        g_string_free(buf, TRUE);
        return NULL;
    }
    return g_string_free(buf, FALSE);
}

static void rpc_simple(const char *cmd) {
    char req[128];
    snprintf(req, sizeof(req), "{\"cmd\":\"%s\"}", cmd);
    g_free(rpc_call(req));
}

// ---------- 宿主 → 页面 ----------

static void run_js(const char *script) {
    if (!g_view) return;
#if WEBKIT_CHECK_VERSION(2, 40, 0)
    webkit_web_view_evaluate_javascript(g_view, script, -1, NULL, NULL, NULL, NULL, NULL);
#else
    webkit_web_view_run_javascript(g_view, script, NULL, NULL, NULL);
#endif
}

static void render_patch(const char *patch_json) {
    if (g_getenv("YIQI_UI_DEBUG")) g_printerr("[yiqi-ui] render %s\n", patch_json);
    char *js = g_strdup_printf("window.yiqiRender && window.yiqiRender(%s);", patch_json);
    run_js(js);
    g_free(js);
}

static void push_theme(void) {
    if (!g_page_ready) return;
    char *q = json_quote(g_theme ? g_theme : "");
    char *patch = g_strdup_printf("{\"theme\":%s}", q);
    render_patch(patch);
    g_free(patch);
    g_free(q);
}

// ---------- 隔空传送：系统通知 ----------

// 守护进程每保存一个收到的文件就把 airdrop_notice.seq 加一；第一次读到时只记下来，不补发旧通知。
static void airdrop_maybe_notify(JSCValue *resp) {
    JSCValue *n = json_prop(resp, "airdrop_notice");
    if (!n) return;
    gint64 seq = (gint64)json_num(n, "seq");
    if (g_notice_seq >= 0 && seq > g_notice_seq) {
        char *id = json_str(n, "id");
        char *name = json_str(n, "name");
        GNotification *note = g_notification_new("一炁输入法");
        char *body = g_strdup_printf("文件已保存到下载目录中的 YiQi 文件夹\n%s", name);
        g_notification_set_body(note, body);
        g_notification_add_button_with_target(note, "在文件管理器中打开", "app.airdrop-reveal", "s", id);
        g_notification_set_default_action_and_target(note, "app.airdrop-reveal", "s", id);
        g_application_send_notification(G_APPLICATION(g_app), "yiqi-airdrop-saved", note);
        g_object_unref(note);
        g_free(body);
        g_free(id);
        g_free(name);
    }
    g_notice_seq = seq;
    g_object_unref(n);
}

// 处理守护进程回的快照：更新托盘状态；页面已就绪时把 ui 里变化的字段（及 force 指定的字段）发给页面。
static void apply_state(const char *resp_text, const char *const *force) {
    JSCValue *resp = json_parse(resp_text);
    if (!resp) return;

    char *scheme = json_str(resp, "scheme");
    char *upd = json_str(resp, "update_version");
    gboolean menu_changed = set_str(&g_scheme, scheme);
    menu_changed |= set_str(&g_update_version, upd);
    JSCValue *hk = json_prop(resp, "hotkey");
    if (hk) {
        char *label = json_str(hk, "label");
        menu_changed |= set_str(&g_hotkey_label, label);
        g_free(label);
        g_object_unref(hk);
    }
    g_free(scheme);
    g_free(upd);
    if (menu_changed) emit_menu_updated();
    airdrop_maybe_notify(resp);

    JSCValue *ui = json_prop(resp, "ui");
    if (ui && g_page_ready && g_view) {
        JSCValue *patch = jsc_value_new_object(g_jsc, NULL, NULL);
        gboolean any = FALSE;
        char **keys = jsc_value_object_enumerate_properties(ui);
        for (char **k = keys; k && *k; k++) {
            JSCValue *v = jsc_value_object_get_property(ui, *k);
            char *j = jsc_value_to_json(v, 0);
            gboolean forced = FALSE;
            for (const char *const *f = force; f && *f; f++) {
                if (strcmp(*f, *k) == 0) forced = TRUE;
            }
            const char *prev = g_hash_table_lookup(g_rendered, *k);
            if (forced || g_strcmp0(prev, j) != 0) {
                jsc_value_object_set_property(patch, *k, v);
                g_hash_table_replace(g_rendered, g_strdup(*k), j);
                any = TRUE;
            } else {
                g_free(j);
            }
            g_object_unref(v);
        }
        g_strfreev(keys);
        if (any) {
            char *pj = jsc_value_to_json(patch, 0);
            render_patch(pj);
            g_free(pj);
        }
        g_object_unref(patch);
    }
    if (ui) g_object_unref(ui);
    g_object_unref(resp);
}

// 重新下发完整快照（页面就绪、窗口重新打开时）
static void push_full_snapshot(void) {
    if (!g_page_ready) return;
    g_hash_table_remove_all(g_rendered);
    push_theme();
    char *resp = rpc_call("{\"cmd\":\"state\"}");
    if (resp) {
        apply_state(resp, NULL);
        g_free(resp);
    } else {
        render_patch("{\"status\":\"offline\",\"statusLabel\":\"一炁后台服务没有运行，请重新打开一炁输入法\"}");
    }
}

static void refresh_state(void) {
    char *resp = rpc_call("{\"cmd\":\"state\"}");
    if (resp) {
        apply_state(resp, NULL);
        g_free(resp);
    }
}

static gboolean on_poll_timer(gpointer data) {
    (void)data;
    g_poll_tick++;
    gboolean visible = g_win && gtk_widget_get_visible(g_win);
    // 窗口打开时每秒刷新（邀请倒计时、连接状态、下载进度）；只有托盘时每 3 秒刷新一次菜单状态。
    if (visible || g_poll_tick % 3 == 0) refresh_state();
    return G_SOURCE_CONTINUE;
}

// ---------- 页面 → 宿主 ----------

static void fit_height(int css_height);
static int g_applied_width = 0;

// 窗口宽度刚变过时，量到的缩放可能是调整途中的中间值；稍后再量一次，直到宽度不再变化。
static gboolean on_remeasure(gpointer d) {
    (void)d;
    fit_height(g_content_height);
    return G_SOURCE_REMOVE;
}

// 按页面内容高度双向调整窗口：宽度固定为 560 CSS 像素，高度跟随 contentSize，变高后也能缩回；最高不超过工作区。
static void apply_window_size(void) {
    if (!g_win || !g_view) return;
    int max_w = 4096, max_h = 900;
    GdkDisplay *display = gtk_widget_get_display(g_win);
    GdkMonitor *mon = NULL;
    GdkWindow *gw = gtk_widget_get_window(g_win);
    if (gw) mon = gdk_display_get_monitor_at_window(display, gw);
    if (!mon) mon = gdk_display_get_primary_monitor(display);
    if (!mon && gdk_display_get_n_monitors(display) > 0) mon = gdk_display_get_monitor(display, 0);
    if (mon) {
        GdkRectangle wa;
        gdk_monitor_get_workarea(mon, &wa);
        max_w = wa.width - 32;
        max_h = wa.height - 64;
    }
    int w = MIN((int)(WINDOW_WIDTH * g_zoom + 0.5), MAX(320, max_w));
    int css_h = g_content_height > 0 ? g_content_height : DEFAULT_HEIGHT;
    int h = CLAMP((int)(css_h * g_zoom + 0.5), MIN_HEIGHT, MAX(MIN_HEIGHT, max_h));
    // 每次都把最小 = 最大设成目标尺寸：浮动窗口管理器据此双向缩放，平铺式（如 niri）也会把它当固定尺寸窗口浮动显示。
    GdkGeometry geo = { 0 };
    geo.min_width = geo.max_width = w;
    geo.min_height = geo.max_height = h;
    gtk_window_set_geometry_hints(GTK_WINDOW(g_win), NULL, &geo, GDK_HINT_MIN_SIZE | GDK_HINT_MAX_SIZE);
    gtk_window_resize(GTK_WINDOW(g_win), w, h);
    if (w != g_applied_width) {
        g_applied_width = w;
        g_timeout_add(300, on_remeasure, NULL);
    }
    if (g_getenv("YIQI_UI_DEBUG")) g_printerr("[yiqi-ui] window %dx%d (css height %d, zoom %.2f)\n", w, h, css_h, g_zoom);
}

// 量出实际缩放：GTK 里网页控件的宽度 ÷ 页面的 CSS 视口宽度。系统放大或高 DPI 让页面按比例变大时，
// 窗口跟着按比例放大，页面始终按 560 CSS 像素排版（否则会挤成一半宽，邀请码等内容被迫折行、高度暴涨）。
static void on_viewport_width(GObject *src, GAsyncResult *res, gpointer d) {
    (void)d;
    double css_w = 0;
#if WEBKIT_CHECK_VERSION(2, 40, 0)
    JSCValue *v = webkit_web_view_evaluate_javascript_finish(WEBKIT_WEB_VIEW(src), res, NULL);
    if (v) {
        if (jsc_value_is_number(v)) css_w = jsc_value_to_double(v);
        g_object_unref(v);
    }
#else
    WebKitJavascriptResult *r = webkit_web_view_run_javascript_finish(WEBKIT_WEB_VIEW(src), res, NULL);
    if (r) {
        JSCValue *v = webkit_javascript_result_get_js_value(r);
        if (v && jsc_value_is_number(v)) css_w = jsc_value_to_double(v);
        webkit_javascript_result_unref(r);
    }
#endif
    if (!g_view || src != G_OBJECT(g_view)) return;
    int widget_w = gtk_widget_get_allocated_width(GTK_WIDGET(g_view));
    if (css_w > 0 && widget_w > 0) {
        double z = (double)widget_w / css_w;
        z = (double)(int)(z * 100 + 0.5) / 100; // 取两位小数，避免反复微调
        if (z >= 0.5 && z <= 4) g_zoom = z;
    }
    apply_window_size();
}

static void fit_height(int css_height) {
    if (!g_win || !g_view || css_height <= 0) return;
    g_content_height = css_height;
#if WEBKIT_CHECK_VERSION(2, 40, 0)
    webkit_web_view_evaluate_javascript(g_view, "window.innerWidth", -1, NULL, NULL, NULL, on_viewport_width, NULL);
#else
    webkit_web_view_run_javascript(g_view, "window.innerWidth", NULL, on_viewport_width, NULL);
#endif
}

static void forward_action(const char *action, const char *action_json) {
    char *req = g_strdup_printf("{\"cmd\":\"ui\",\"ui\":%s}", action_json);
    char *resp = rpc_call(req);
    g_free(req);
    if (!resp) {
        render_patch("{\"message\":\"一炁后台服务没有响应，请稍后再试或重新打开一炁输入法\"}");
        return;
    }
    // 页面对这些动作做了先行显示，回包时无论是否变化都重发对应字段，以守护进程的结果为准。
    static const char *const scheme_keys[] = { "scheme", NULL };
    static const char *const hotkey_keys[] = { "hotkeyLabel", "hotkeyIsDefault", "hotkeyError", NULL };
    static const char *const beta_keys[] = { "betaUpdates", NULL };
    const char *const *force = NULL;
    if (strcmp(action, "chooseScheme") == 0) force = scheme_keys;
    else if (strcmp(action, "setHotkey") == 0 || strcmp(action, "resetHotkey") == 0) force = hotkey_keys;
    else if (strcmp(action, "setBetaUpdates") == 0) force = beta_keys;
    apply_state(resp, force);
    g_free(resp);
}

// ---------- 隔空传送：原生选文件 / 拖放 ----------
// 安全边界：页面只发设备 ID；本地路径只来自 GtkFileChooserNative 或这里捕获的原生拖放数据，经 airdrop_send 交给守护进程。

static void airdrop_send_path(const char *device_id, const char *path, gboolean drop) {
    char *qid = json_quote(device_id);
    char *qpath = json_quote(path);
    char *req = g_strdup_printf("{\"cmd\":\"airdrop_send\",\"to\":%s,\"path\":%s,\"drop\":%s}", qid, qpath, drop ? "true" : "false");
    char *resp = rpc_call(req);
    if (resp) {
        apply_state(resp, NULL);
        g_free(resp);
    } else {
        render_patch("{\"message\":\"一炁后台服务没有响应，请稍后再试或重新打开一炁输入法\"}");
    }
    g_free(req);
    g_free(qpath);
    g_free(qid);
}

static void page_note(const char *text) {
    char *q = json_quote(text);
    char *js = g_strdup_printf("window.yiqiAirNote && window.yiqiAirNote(%s);", q);
    run_js(js);
    g_free(js);
    g_free(q);
}

static void on_pick_response(GtkNativeDialog *dialog, gint response, gpointer data) {
    char *device_id = data;
    if (response == GTK_RESPONSE_ACCEPT) {
        char *path = gtk_file_chooser_get_filename(GTK_FILE_CHOOSER(dialog));
        if (path) airdrop_send_path(device_id, path, FALSE);
        else page_note("只能发送本机上的文件");
        g_free(path);
    }
    g_free(device_id);
    g_object_unref(dialog);
}

// 「传文件」：弹系统单文件选择器（走 xdg-desktop-portal 时也能用），取消不创建任务。
static void airdrop_pick(const char *device_id) {
    GtkFileChooserNative *fc = gtk_file_chooser_native_new("选择要发送的文件", g_win ? GTK_WINDOW(g_win) : NULL,
                                                           GTK_FILE_CHOOSER_ACTION_OPEN, "发送", "取消");
    gtk_file_chooser_set_select_multiple(GTK_FILE_CHOOSER(fc), FALSE);
    gtk_file_chooser_set_local_only(GTK_FILE_CHOOSER(fc), TRUE);
    gtk_native_dialog_set_modal(GTK_NATIVE_DIALOG(fc), TRUE);
    g_signal_connect(fc, "response", G_CALLBACK(on_pick_response), g_strdup(device_id));
    gtk_native_dialog_show(GTK_NATIVE_DIALOG(fc));
}

// WebKit 处理拖放前先拿到原生 URI 列表（拖进窗口时 WebKit 就会取数据，松手时已是本次拖动的内容）。
static void on_drag_data_received(GtkWidget *w, GdkDragContext *ctx, gint x, gint y, GtkSelectionData *sel,
                                  guint info, guint time, gpointer d) {
    (void)w; (void)ctx; (void)x; (void)y; (void)info; (void)time; (void)d;
    char **uris = gtk_selection_data_get_uris(sel);
    if (!uris) return;
    g_strfreev(g_drop_uris);
    g_drop_uris = uris;
    gint64 now = g_get_monotonic_time();
    if (g_drop_released && now - g_drop_at < G_USEC_PER_SEC) return; // 松手后 WebKit 再取一次数据
    g_drop_released = FALSE; // 新的一次拖动
    g_drop_at = now;
}

static void drop_clear(void) {
    g_strfreev(g_drop_uris);
    g_drop_uris = NULL;
    g_drop_released = FALSE;
}

static gboolean drop_clear_any(gpointer d) {
    (void)d;
    g_drop_clear_id = 0;
    drop_clear();
    return G_SOURCE_REMOVE;
}

static gboolean drop_clear_unreleased(gpointer d) {
    (void)d;
    g_drop_clear_id = 0;
    if (!g_drop_released) drop_clear();
    return G_SOURCE_REMOVE;
}

// GTK 在松手时先发 drag-leave 再发 drag-drop；所以离开时稍等片刻，没等到松手（拖走 / 取消）就清除。
static void on_drag_leave(GtkWidget *w, GdkDragContext *ctx, guint time, gpointer d) {
    (void)w; (void)ctx; (void)time; (void)d;
    if (g_drop_clear_id) g_source_remove(g_drop_clear_id);
    g_drop_clear_id = g_timeout_add(200, drop_clear_unreleased, NULL);
}

// 真正松手：标记本次数据可用，交给 WebKit 继续派发 DOM drop（返回 FALSE）。
static gboolean on_drag_drop(GtkWidget *w, GdkDragContext *ctx, gint x, gint y, guint time, gpointer d) {
    (void)w; (void)ctx; (void)x; (void)y; (void)time; (void)d;
    g_drop_released = TRUE;
    g_drop_at = g_get_monotonic_time();
    if (g_drop_clear_id) g_source_remove(g_drop_clear_id);
    g_drop_clear_id = g_timeout_add(5000, drop_clear_any, NULL); // 页面没取用（没落在设备上）也不留存
    return FALSE;
}

// 页面报告文件落在某台设备上：用刚才捕获的原生数据，必须恰好一个本地文件，再交给守护进程让页面确认。
static void airdrop_drop(const char *device_id) {
    char **uris = g_drop_uris;
    gboolean fresh = uris && g_drop_released && g_get_monotonic_time() - g_drop_at < 5 * G_USEC_PER_SEC;
    g_drop_uris = NULL; // 单次消费
    g_drop_released = FALSE;
    if (!fresh || !uris[0]) {
        page_note("请重新拖入文件");
    } else if (uris[1]) {
        page_note("一次只能发送一个文件");
    } else {
        char *path = g_filename_from_uri(uris[0], NULL, NULL);
        if (path) airdrop_send_path(device_id, path, TRUE);
        else page_note("只能发送本机上的文件");
        g_free(path);
    }
    g_strfreev(uris);
}

static void on_airdrop_reveal(GSimpleAction *a, GVariant *param, gpointer d) {
    (void)a; (void)d;
    char *q = json_quote(g_variant_get_string(param, NULL));
    char *req = g_strdup_printf("{\"cmd\":\"ui\",\"ui\":{\"action\":\"airdropReveal\",\"transferId\":%s}}", q);
    g_free(rpc_call(req));
    g_free(req);
    g_free(q);
}

static void on_script_message(WebKitUserContentManager *ucm, WebKitJavascriptResult *res, gpointer data) {
    (void)ucm; (void)data;
    JSCValue *raw = webkit_javascript_result_get_js_value(res);
    if (!raw || !jsc_value_is_string(raw)) return;
    char *text = jsc_value_to_string(raw);
    if (g_getenv("YIQI_UI_DEBUG")) g_printerr("[yiqi-ui] page %s\n", text);
    JSCValue *msg = json_parse(text);
    g_free(text);
    if (!msg) return;

    char *action = json_str(msg, "action");
    if (strcmp(action, "ready") == 0) {
        g_page_ready = TRUE;
        push_full_snapshot();
    } else if (strcmp(action, "contentSize") == 0) {
        fit_height((int)(json_num(msg, "height") + 0.5));
    } else if (strcmp(action, "airdropPick") == 0 || strcmp(action, "airdropDrop") == 0) {
        char *device_id = json_str(msg, "deviceId");
        if (*device_id) {
            if (strcmp(action, "airdropPick") == 0) airdrop_pick(device_id);
            else airdrop_drop(device_id);
        }
        g_free(device_id);
    } else if (*action) {
        char *canonical = jsc_value_to_json(msg, 0);
        forward_action(action, canonical);
        g_free(canonical);
    }
    g_free(action);
    g_object_unref(msg);
}

// ---------- 页面资源 ----------

static gboolean is_ui_dir(const char *dir) {
    char *index = g_build_filename(dir, "index.html", NULL);
    gboolean ok = g_file_test(index, G_FILE_TEST_IS_REGULAR);
    g_free(index);
    return ok;
}

// 依次找：YIQI_UI_DIR → 可执行文件旁（../share/yiqi/desktop-ui、../desktop-ui、desktop-ui）→ XDG 数据目录。
static char *find_ui_dir(void) {
    const char *env = g_getenv("YIQI_UI_DIR");
    if (env && *env && is_ui_dir(env)) return g_strdup(env);

    char *exe = g_file_read_link("/proc/self/exe", NULL);
    if (exe) {
        char *bin = g_path_get_dirname(exe);
        const char *rel[] = { "../share/yiqi/desktop-ui", "../desktop-ui", "desktop-ui", NULL };
        for (int i = 0; rel[i]; i++) {
            char *p = g_build_filename(bin, rel[i], NULL);
            char *canon = g_canonicalize_filename(p, NULL);
            g_free(p);
            if (is_ui_dir(canon)) {
                g_free(bin);
                g_free(exe);
                return canon;
            }
            g_free(canon);
        }
        g_free(bin);
        g_free(exe);
    }

    char *user = g_build_filename(g_get_user_data_dir(), "yiqi", "desktop-ui", NULL);
    if (is_ui_dir(user)) return user;
    g_free(user);
    for (const char *const *d = g_get_system_data_dirs(); d && *d; d++) {
        char *p = g_build_filename(*d, "yiqi", "desktop-ui", NULL);
        if (is_ui_dir(p)) return p;
        g_free(p);
    }
    return NULL;
}

#ifdef YIQI_EMBED_UI
// 构建时用 glib-compile-resources 把 desktop-ui 打进二进制，作为找不到安装目录时的兜底（yiqi://ui/index.html）。
#define UI_RESOURCE_PREFIX "/im/yiqi/desktop-ui"

static const char *mime_for(const char *path) {
    if (g_str_has_suffix(path, ".html")) return "text/html";
    if (g_str_has_suffix(path, ".css")) return "text/css";
    if (g_str_has_suffix(path, ".js")) return "application/javascript";
    if (g_str_has_suffix(path, ".svg")) return "image/svg+xml";
    if (g_str_has_suffix(path, ".png")) return "image/png";
    return "application/octet-stream";
}

static void on_ui_scheme(WebKitURISchemeRequest *req, gpointer data) {
    (void)data;
    const char *path = webkit_uri_scheme_request_get_path(req);
    if (!path || !*path || strcmp(path, "/") == 0) path = "/index.html";
    char *rpath = g_strconcat(UI_RESOURCE_PREFIX, path, NULL);
    GError *err = NULL;
    GBytes *bytes = g_resources_lookup_data(rpath, G_RESOURCE_LOOKUP_FLAGS_NONE, &err);
    g_free(rpath);
    if (!bytes) {
        webkit_uri_scheme_request_finish_error(req, err);
        g_error_free(err);
        return;
    }
    GInputStream *stream = g_memory_input_stream_new_from_bytes(bytes);
    webkit_uri_scheme_request_finish(req, stream, (gint64)g_bytes_get_size(bytes), mime_for(path));
    g_object_unref(stream);
    g_bytes_unref(bytes);
}
#endif

static char *ui_start_uri(void) {
    char *dir = find_ui_dir();
    if (dir) {
        char *index = g_build_filename(dir, "index.html", NULL);
        char *uri = g_filename_to_uri(index, NULL, NULL);
        g_free(index);
        g_free(dir);
        return uri;
    }
#ifdef YIQI_EMBED_UI
    return g_strdup("yiqi://ui/index.html");
#else
    return NULL;
#endif
}

// ---------- 深浅色 ----------

static int g_portal_scheme = -1; // 桌面门户 color-scheme：0 无偏好 / 1 深色 / 2 浅色；-1 读不到

static GVariant *unwrap_variant(GVariant *v) {
    while (v && g_variant_is_of_type(v, G_VARIANT_TYPE_VARIANT)) {
        GVariant *inner = g_variant_get_variant(v);
        g_variant_unref(v);
        v = inner;
    }
    return v;
}

static void update_theme(void) {
    const char *theme;
    if (g_portal_scheme == 1) {
        theme = "dark";
    } else if (g_portal_scheme == 0 || g_portal_scheme == 2) {
        theme = "light";
    } else {
        gboolean prefer_dark = FALSE;
        char *name = NULL;
        GtkSettings *s = gtk_settings_get_default();
        if (s) g_object_get(s, "gtk-application-prefer-dark-theme", &prefer_dark, "gtk-theme-name", &name, NULL);
        char *lower = name ? g_ascii_strdown(name, -1) : NULL;
        theme = (prefer_dark || (lower && strstr(lower, "dark"))) ? "dark" : "light";
        g_free(lower);
        g_free(name);
    }
    if (set_str(&g_theme, theme)) {
        if (g_view) {
            GdkRGBA bg;
            gdk_rgba_parse(&bg, strcmp(theme, "dark") == 0 ? "#121214" : "#F2F3F7");
            webkit_web_view_set_background_color(g_view, &bg);
        }
        push_theme();
    }
}

static void on_portal_setting_changed(GDBusConnection *c, const char *sender, const char *path, const char *iface,
                                      const char *signal, GVariant *params, gpointer data) {
    (void)c; (void)sender; (void)path; (void)iface; (void)signal; (void)data;
    const char *ns = NULL, *key = NULL;
    GVariant *val = NULL;
    g_variant_get(params, "(&s&sv)", &ns, &key, &val);
    if (ns && key && strcmp(ns, "org.freedesktop.appearance") == 0 && strcmp(key, "color-scheme") == 0) {
        val = unwrap_variant(val);
        if (val && g_variant_is_of_type(val, G_VARIANT_TYPE_UINT32)) g_portal_scheme = (int)g_variant_get_uint32(val);
        update_theme();
    }
    if (val) g_variant_unref(val);
}

static void on_gtk_theme_changed(GObject *o, GParamSpec *p, gpointer d) {
    (void)o; (void)p; (void)d;
    update_theme();
}

static void setup_theme_watch(void) {
    if (g_bus) {
        const char *methods[] = { "ReadOne", "Read", NULL };
        for (int i = 0; methods[i] && g_portal_scheme < 0; i++) {
            GVariant *r = g_dbus_connection_call_sync(
                g_bus, "org.freedesktop.portal.Desktop", "/org/freedesktop/portal/desktop",
                "org.freedesktop.portal.Settings", methods[i],
                g_variant_new("(ss)", "org.freedesktop.appearance", "color-scheme"),
                NULL, G_DBUS_CALL_FLAGS_NONE, 800, NULL, NULL);
            if (!r) continue;
            GVariant *v = unwrap_variant(g_variant_get_child_value(r, 0));
            if (v && g_variant_is_of_type(v, G_VARIANT_TYPE_UINT32)) g_portal_scheme = (int)g_variant_get_uint32(v);
            if (v) g_variant_unref(v);
            g_variant_unref(r);
        }
        g_dbus_connection_signal_subscribe(
            g_bus, "org.freedesktop.portal.Desktop", "org.freedesktop.portal.Settings", "SettingChanged",
            "/org/freedesktop/portal/desktop", NULL, G_DBUS_SIGNAL_FLAGS_NONE,
            on_portal_setting_changed, NULL, NULL);
    }
    GtkSettings *s = gtk_settings_get_default();
    if (s) {
        g_signal_connect(s, "notify::gtk-application-prefer-dark-theme", G_CALLBACK(on_gtk_theme_changed), NULL);
        g_signal_connect(s, "notify::gtk-theme-name", G_CALLBACK(on_gtk_theme_changed), NULL);
    }
    update_theme();
}

// ---------- 设置窗口 ----------

static gboolean on_win_delete(GtkWidget *w, GdkEvent *e, gpointer d) {
    (void)e; (void)d;
    rpc_simple("stop_invite");
    if (g_tray_mode) {
        // 关窗只隐藏，托盘与 yiqi 守护进程继续在后台同步
        gtk_widget_hide(w);
        return TRUE;
    }
    return FALSE;
}

static void on_win_destroy(GtkWidget *w, gpointer d) {
    (void)w; (void)d;
    g_win = NULL;
    g_view = NULL;
    g_page_ready = FALSE;
}

static gboolean on_context_menu(WebKitWebView *v, WebKitContextMenu *m, GdkEvent *e, WebKitHitTestResult *h, gpointer d) {
    (void)v; (void)m; (void)e; (void)h; (void)d;
    return g_getenv("YIQI_UI_DEBUG") == NULL; // 屏蔽右键菜单（调试时保留「检查元素」）
}

// 只允许加载设置页自身，拦掉任何跳转与新窗口
static gboolean on_decide_policy(WebKitWebView *v, WebKitPolicyDecision *dec, WebKitPolicyDecisionType type, gpointer d) {
    (void)v; (void)d;
    if (type == WEBKIT_POLICY_DECISION_TYPE_NEW_WINDOW_ACTION) {
        webkit_policy_decision_ignore(dec);
        return TRUE;
    }
    if (type == WEBKIT_POLICY_DECISION_TYPE_NAVIGATION_ACTION) {
        WebKitNavigationAction *act = webkit_navigation_policy_decision_get_navigation_action(WEBKIT_NAVIGATION_POLICY_DECISION(dec));
        const char *uri = webkit_uri_request_get_uri(webkit_navigation_action_get_request(act));
        size_t n = g_ui_uri ? strlen(g_ui_uri) : 0;
        gboolean self = uri && n && strncmp(uri, g_ui_uri, n) == 0 && (uri[n] == '\0' || uri[n] == '#' || uri[n] == '?');
        if (!self) {
            webkit_policy_decision_ignore(dec);
            return TRUE;
        }
    }
    return FALSE;
}

// 网页进程崩溃时重新加载设置页，页面会再发 ready 拿完整快照
static void on_web_process_terminated(WebKitWebView *v, WebKitWebProcessTerminationReason reason, gpointer d) {
    (void)d;
    g_printerr("[yiqi-ui] web process terminated (%d), reloading\n", (int)reason);
    g_page_ready = FALSE;
    webkit_web_view_reload(v);
}

static gboolean on_load_failed(WebKitWebView *v, WebKitLoadEvent ev, const char *uri, GError *err, gpointer d) {
    (void)v; (void)ev; (void)d;
    g_printerr("[yiqi-ui] load failed %s: %s\n", uri ? uri : "", err ? err->message : "");
    return FALSE;
}

static void on_load_changed(WebKitWebView *v, WebKitLoadEvent ev, gpointer d) {
    (void)d;
    if (g_getenv("YIQI_UI_DEBUG")) g_printerr("[yiqi-ui] load event %d %s\n", (int)ev, webkit_web_view_get_uri(v));
}

static void show_missing_ui(void) {
    GtkWidget *box = gtk_box_new(GTK_ORIENTATION_VERTICAL, 8);
    gtk_container_set_border_width(GTK_CONTAINER(box), 24);
    GtkWidget *l = gtk_label_new("找不到一炁设置页面文件，请重新安装一炁输入法。");
    gtk_label_set_line_wrap(GTK_LABEL(l), TRUE);
    gtk_box_pack_start(GTK_BOX(box), l, TRUE, TRUE, 0);
    gtk_container_add(GTK_CONTAINER(g_win), box);
    gtk_window_set_default_size(GTK_WINDOW(g_win), WINDOW_WIDTH, 160);
}

static void build_window(void) {
    g_win = gtk_application_window_new(g_app);
    gtk_window_set_title(GTK_WINDOW(g_win), "一炁输入法");
    gtk_window_set_icon_name(GTK_WINDOW(g_win), "yiqi");
    gtk_window_set_default_size(GTK_WINDOW(g_win), WINDOW_WIDTH, DEFAULT_HEIGHT);
    gtk_window_set_position(GTK_WINDOW(g_win), GTK_WIN_POS_CENTER);
    g_signal_connect(g_win, "delete-event", G_CALLBACK(on_win_delete), NULL);
    g_signal_connect(g_win, "destroy", G_CALLBACK(on_win_destroy), NULL);

    char *uri = ui_start_uri();
    if (!uri) {
        show_missing_ui();
        return;
    }

    WebKitWebContext *ctx = webkit_web_context_get_default();
    webkit_web_context_set_cache_model(ctx, WEBKIT_CACHE_MODEL_DOCUMENT_VIEWER);
#ifdef YIQI_EMBED_UI
    static gboolean scheme_registered = FALSE;
    if (!scheme_registered) {
        scheme_registered = TRUE;
        webkit_web_context_register_uri_scheme(ctx, "yiqi", on_ui_scheme, NULL, NULL);
        webkit_security_manager_register_uri_scheme_as_secure(webkit_web_context_get_security_manager(ctx), "yiqi");
    }
#endif

    // 先注册 message handler 再加载页面（BRIDGE.md 第 6 节）
    WebKitUserContentManager *ucm = webkit_user_content_manager_new();
    g_signal_connect(ucm, "script-message-received::yiqi", G_CALLBACK(on_script_message), NULL);
    webkit_user_content_manager_register_script_message_handler(ucm, "yiqi");

    g_view = WEBKIT_WEB_VIEW(webkit_web_view_new_with_user_content_manager(ucm));
    g_object_unref(ucm);
    WebKitSettings *ws = webkit_web_view_get_settings(g_view);
    gboolean debug = g_getenv("YIQI_UI_DEBUG") != NULL;
    webkit_settings_set_enable_developer_extras(ws, debug);
    webkit_settings_set_enable_write_console_messages_to_stdout(ws, debug);
    webkit_settings_set_enable_back_forward_navigation_gestures(ws, FALSE);
    g_signal_connect(g_view, "context-menu", G_CALLBACK(on_context_menu), NULL);
    g_signal_connect(g_view, "decide-policy", G_CALLBACK(on_decide_policy), NULL);
    g_signal_connect(g_view, "web-process-terminated", G_CALLBACK(on_web_process_terminated), NULL);
    g_signal_connect(g_view, "load-failed", G_CALLBACK(on_load_failed), NULL);
    g_signal_connect(g_view, "load-changed", G_CALLBACK(on_load_changed), NULL);
    g_signal_connect(g_view, "drag-data-received", G_CALLBACK(on_drag_data_received), NULL);
    g_signal_connect(g_view, "drag-leave", G_CALLBACK(on_drag_leave), NULL);
    g_signal_connect(g_view, "drag-drop", G_CALLBACK(on_drag_drop), NULL);

    GdkRGBA bg;
    gdk_rgba_parse(&bg, g_strcmp0(g_theme, "dark") == 0 ? "#121214" : "#F2F3F7");
    webkit_web_view_set_background_color(g_view, &bg);

    gtk_container_add(GTK_CONTAINER(g_win), GTK_WIDGET(g_view));
    if (g_getenv("YIQI_UI_DEBUG")) g_printerr("[yiqi-ui] load %s\n", uri);
    g_free(g_ui_uri);
    g_ui_uri = g_strdup(uri);
    webkit_web_view_load_uri(g_view, uri);
    g_free(uri);
}

static void open_settings_window(void) {
    gboolean fresh = (g_win == NULL);
    if (fresh) build_window();
    g_free(rpc_call("{\"cmd\":\"check_update\",\"manual\":false}"));
    gtk_widget_show_all(g_win);
    gtk_window_present(GTK_WINDOW(g_win));
    if (!fresh) push_full_snapshot(); // 再次打开：重发完整快照；新建的窗口等页面发 ready
}

// ---------- 托盘（StatusNotifierItem + DBusMenu） ----------
// C2, C6: 通过标准 DBus StatusNotifierItem + DBusMenu 提供跨桌面（GNOME/KDE/XFCE/Waybar）托盘图标与菜单。

static const char *sni_xml =
    "<node>"
    "  <interface name='org.kde.StatusNotifierItem'>"
    "    <property name='Category' type='s' access='read'/>"
    "    <property name='Id' type='s' access='read'/>"
    "    <property name='Title' type='s' access='read'/>"
    "    <property name='Status' type='s' access='read'/>"
    "    <property name='IconName' type='s' access='read'/>"
    "    <property name='Menu' type='o' access='read'/>"
    "    <property name='ItemIsMenu' type='b' access='read'/>"
    "    <method name='Activate'><arg type='i' name='x' direction='in'/><arg type='i' name='y' direction='in'/></method>"
    "  </interface>"
    "</node>";

static const char *menu_xml =
    "<node>"
    "  <interface name='com.canonical.dbusmenu'>"
    "    <property name='Version' type='u' access='read'/>"
    "    <property name='Status' type='s' access='read'/>"
    "    <method name='GetLayout'>"
    "      <arg type='i' name='parentId' direction='in'/>"
    "      <arg type='i' name='recursionDepth' direction='in'/>"
    "      <arg type='as' name='propertyNames' direction='in'/>"
    "      <arg type='u' name='revision' direction='out'/>"
    "      <arg type='(ia{sv}av)' name='layout' direction='out'/>"
    "    </method>"
    "    <method name='Event'>"
    "      <arg type='i' name='id' direction='in'/>"
    "      <arg type='s' name='eventId' direction='in'/>"
    "      <arg type='v' name='data' direction='in'/>"
    "      <arg type='u' name='timestamp' direction='in'/>"
    "    </method>"
    "    <method name='AboutToShow'>"
    "      <arg type='i' name='id' direction='in'/>"
    "      <arg type='b' name='needUpdate' direction='out'/>"
    "    </method>"
    "    <signal name='LayoutUpdated'><arg type='u' name='revision'/><arg type='i' name='parent'/></signal>"
    "  </interface>"
    "</node>";

enum { MENU_SETTINGS = 1, MENU_UPDATE = 2, MENU_CHECK = 3, MENU_TOGGLE = 5, MENU_QUIT = 7 };

static void emit_menu_updated(void) {
    if (!g_bus) return;
    g_menu_rev++;
    g_dbus_connection_emit_signal(g_bus, NULL, "/MenuBar", "com.canonical.dbusmenu", "LayoutUpdated",
                                  g_variant_new("(ui)", g_menu_rev, 0), NULL);
}

static GVariant *menu_item(int id, const char *label, gboolean sep) {
    GVariantBuilder props;
    g_variant_builder_init(&props, G_VARIANT_TYPE("a{sv}"));
    if (sep) {
        g_variant_builder_add(&props, "{sv}", "type", g_variant_new_string("separator"));
    } else {
        g_variant_builder_add(&props, "{sv}", "label", g_variant_new_string(label));
        g_variant_builder_add(&props, "{sv}", "enabled", g_variant_new_boolean(TRUE));
        g_variant_builder_add(&props, "{sv}", "visible", g_variant_new_boolean(TRUE));
    }
    GVariantBuilder empty;
    g_variant_builder_init(&empty, G_VARIANT_TYPE("av"));
    return g_variant_new("(ia{sv}av)", id, &props, &empty);
}

static void sni_method_call(GDBusConnection *c, const char *s, const char *p, const char *i,
                            const char *m, GVariant *params, GDBusMethodInvocation *inv, gpointer ud) {
    (void)c; (void)s; (void)p; (void)i; (void)params; (void)ud;
    if (strcmp(m, "Activate") == 0) open_settings_window();
    g_dbus_method_invocation_return_value(inv, NULL);
}

static GVariant *sni_get_prop(GDBusConnection *c, const char *s, const char *p, const char *i,
                              const char *prop, GError **e, gpointer ud) {
    (void)c; (void)s; (void)p; (void)i; (void)e; (void)ud;
    if (strcmp(prop, "Category") == 0) return g_variant_new_string("ApplicationStatus");
    if (strcmp(prop, "Id") == 0) return g_variant_new_string("yiqi-input");
    if (strcmp(prop, "Title") == 0) return g_variant_new_string("一炁输入法");
    if (strcmp(prop, "Status") == 0) return g_variant_new_string("Active");
    if (strcmp(prop, "IconName") == 0) return g_variant_new_string("yiqi");
    if (strcmp(prop, "Menu") == 0) return g_variant_new_object_path("/MenuBar");
    if (strcmp(prop, "ItemIsMenu") == 0) return g_variant_new_boolean(FALSE);
    return NULL;
}

static void menu_method_call(GDBusConnection *c, const char *s, const char *p, const char *i,
                             const char *m, GVariant *params, GDBusMethodInvocation *inv, gpointer ud) {
    (void)c; (void)s; (void)p; (void)i; (void)ud;
    if (strcmp(m, "GetLayout") == 0) {
        refresh_state();
        GVariantBuilder children;
        g_variant_builder_init(&children, G_VARIANT_TYPE("av"));
        g_variant_builder_add(&children, "v", menu_item(MENU_SETTINGS, "一炁输入法设置…", FALSE));
        if (g_update_version && *g_update_version) {
            char *ul = g_strdup_printf("有新版本 %s，点此更新…", g_update_version);
            g_variant_builder_add(&children, "v", menu_item(MENU_UPDATE, ul, FALSE));
            g_free(ul);
        }
        g_variant_builder_add(&children, "v", menu_item(MENU_CHECK, "检查更新…", FALSE));
        g_variant_builder_add(&children, "v", menu_item(4, "", TRUE));
        const char *next = g_strcmp0(g_scheme, "rime_frost") == 0 ? "小鹤双拼" : "全拼";
        char *sl = g_strdup_printf("切换至%s（%s）", next,
                                   g_hotkey_label && *g_hotkey_label ? g_hotkey_label : "Ctrl + Shift + 1");
        g_variant_builder_add(&children, "v", menu_item(MENU_TOGGLE, sl, FALSE));
        g_free(sl);
        g_variant_builder_add(&children, "v", menu_item(6, "", TRUE));
        g_variant_builder_add(&children, "v", menu_item(MENU_QUIT, "退出", FALSE));

        GVariantBuilder root_props;
        g_variant_builder_init(&root_props, G_VARIANT_TYPE("a{sv}"));
        g_variant_builder_add(&root_props, "{sv}", "children-display", g_variant_new_string("submenu"));
        GVariant *layout = g_variant_new("(ia{sv}av)", 0, &root_props, &children);
        g_dbus_method_invocation_return_value(inv, g_variant_new("(u@(ia{sv}av))", g_menu_rev, layout));
        return;
    }
    if (strcmp(m, "AboutToShow") == 0) {
        g_dbus_method_invocation_return_value(inv, g_variant_new("(b)", TRUE));
        return;
    }
    if (strcmp(m, "Event") == 0) {
        gint32 id = 0;
        const char *ev = NULL;
        GVariant *val = NULL;
        guint32 ts = 0;
        g_variant_get(params, "(i&svu)", &id, &ev, &val, &ts);
        if (val) g_variant_unref(val);
        // 先回复 DBus，再处理点击（打开窗口可能耗时，避免托盘宿主超时）
        g_dbus_method_invocation_return_value(inv, NULL);
        if (ev && strcmp(ev, "clicked") == 0) {
            if (id == MENU_SETTINGS || id == MENU_UPDATE) {
                open_settings_window();
            } else if (id == MENU_CHECK) {
                open_settings_window();
                g_free(rpc_call("{\"cmd\":\"check_update\",\"manual\":true}"));
                refresh_state();
            } else if (id == MENU_TOGGLE) {
                rpc_simple("toggle_scheme");
                refresh_state();
            } else if (id == MENU_QUIT) {
                rpc_simple("quit");
                g_application_quit(G_APPLICATION(g_app));
            }
        }
        return;
    }
    g_dbus_method_invocation_return_value(inv, NULL);
}

static GVariant *menu_get_prop(GDBusConnection *c, const char *s, const char *p, const char *i,
                               const char *prop, GError **e, gpointer ud) {
    (void)c; (void)s; (void)p; (void)i; (void)e; (void)ud;
    if (strcmp(prop, "Version") == 0) return g_variant_new_uint32(3);
    if (strcmp(prop, "Status") == 0) return g_variant_new_string("normal");
    return NULL;
}

// 托盘宿主（面板）启动晚于我们或重启后，重新登记托盘图标
static void on_watcher_appeared(GDBusConnection *c, const char *name, const char *owner, gpointer d) {
    (void)name; (void)owner; (void)d;
    const char *unique = g_dbus_connection_get_unique_name(c);
    if (!unique) return;
    g_dbus_connection_call(c, "org.kde.StatusNotifierWatcher", "/StatusNotifierWatcher",
                           "org.kde.StatusNotifierWatcher", "RegisterStatusNotifierItem",
                           g_variant_new("(s)", unique), NULL, G_DBUS_CALL_FLAGS_NONE, -1, NULL, NULL, NULL);
}

static void setup_tray(void) {
    if (!g_bus) return;
    static const GDBusInterfaceVTable sni_vt = { sni_method_call, sni_get_prop, NULL, {0} };
    static const GDBusInterfaceVTable menu_vt = { menu_method_call, menu_get_prop, NULL, {0} };

    GDBusNodeInfo *sni_info = g_dbus_node_info_new_for_xml(sni_xml, NULL);
    GDBusNodeInfo *menu_info = g_dbus_node_info_new_for_xml(menu_xml, NULL);
    if (sni_info) {
        g_dbus_connection_register_object(g_bus, "/StatusNotifierItem", sni_info->interfaces[0], &sni_vt, NULL, NULL, NULL);
        g_dbus_node_info_unref(sni_info);
    }
    if (menu_info) {
        g_dbus_connection_register_object(g_bus, "/MenuBar", menu_info->interfaces[0], &menu_vt, NULL, NULL, NULL);
        g_dbus_node_info_unref(menu_info);
    }
    g_bus_watch_name_on_connection(g_bus, "org.kde.StatusNotifierWatcher", G_BUS_NAME_WATCHER_FLAGS_NONE,
                                   on_watcher_appeared, NULL, NULL, NULL);
}

// ---------- 入口 ----------

static int on_command_line(GApplication *app, GApplicationCommandLine *cmdline, gpointer ud) {
    (void)ud;
    int argc = 0;
    char **argv = g_application_command_line_get_arguments(cmdline, &argc);
    gboolean want_tray = FALSE, want_settings = FALSE;
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--tray") == 0) want_tray = TRUE;
        if (strcmp(argv[i], "--settings") == 0) want_settings = TRUE;
    }
    g_strfreev(argv);
    if (!want_tray && !want_settings) want_settings = TRUE;

    static gboolean initialized = FALSE;
    if (!initialized) {
        initialized = TRUE;
        // 必须先让 WebKit 完成初始化再建独立的 JSC 上下文；顺序反过来时 WebKitGTK 2.54 的页面永远不开始加载。
        webkit_web_context_get_default();
        g_jsc = jsc_context_new();
        g_rendered = g_hash_table_new_full(g_str_hash, g_str_equal, g_free, g_free);
        g_bus = g_bus_get_sync(G_BUS_TYPE_SESSION, NULL, NULL);
        GSimpleAction *reveal = g_simple_action_new("airdrop-reveal", G_VARIANT_TYPE_STRING);
        g_signal_connect(reveal, "activate", G_CALLBACK(on_airdrop_reveal), NULL);
        g_action_map_add_action(G_ACTION_MAP(app), G_ACTION(reveal));
        g_object_unref(reveal);
        setup_theme_watch();
        refresh_state();
        g_timeout_add(1000, on_poll_timer, NULL);
    }
    if (want_tray && !g_tray_mode) {
        g_tray_mode = TRUE;
        g_application_hold(app);
        setup_tray();
    }
    if (want_settings) open_settings_window();
    return 0;
}

int main(int argc, char **argv) {
    // QA-D03：WebKitGTK 的 DMABUF 渲染路径会导致深色白底浅字、尺寸通知不完整；用户没显式设置时默认关闭。
    g_setenv("WEBKIT_DISABLE_DMABUF_RENDERER", "1", FALSE);
    g_app = gtk_application_new("im.yiqi.app", G_APPLICATION_HANDLES_COMMAND_LINE);
    g_signal_connect(g_app, "command-line", G_CALLBACK(on_command_line), NULL);
    int rc = g_application_run(G_APPLICATION(g_app), argc, argv);
    g_object_unref(g_app);
    return rc;
}
