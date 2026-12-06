/* native/src/text/cw_text_ft.c —— FreeType 文本光栅/度量（Linux）
 *
 * 与 Win32 版 GDI 文本的语义对齐：
 *   - measure：返回整行 advance 宽度（物理像素）；
 *   - text：x 为行首，y 为文本行上沿，baseline = y + ascent（与 -px 的 GDI 字体一致）。
 *
 * 字体链：CW_FONT > 常见中文字体候选 > /usr/share/fonts 扫描。
 * 逐字符挑字体：优先选能覆盖该码点的 face（中英混排/符号回退），否则回退到主 face
 * 画 .notdef。MVP 不做 kerning/shaping（HarfBuzz 属 Phase 1 之后，见设计文档 §5.3）。
 */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <pthread.h>
#include <dirent.h>
#include <sys/stat.h>

#include <ft2build.h>
#include FT_FREETYPE_H

#include "cw_text_ft.h"

#define CW_MAX_FACES 6
#define CW_CJK_PROBE 0x4E2Du   /* '中'，用于判断字体是否覆盖中文 */

typedef struct text_face {
    FT_Face face;
    int32_t px;        /* 当前 FT_Set_Pixel_Sizes 的字号，0 = 未设置 */
} text_face;

static FT_Library g_lib;
static int g_ready;
static pthread_mutex_t g_mu = PTHREAD_MUTEX_INITIALIZER;
static text_face g_faces[CW_MAX_FACES];
static int g_face_count;

static const char* k_candidates[] = {
    "/usr/share/fonts/truetype/wqy/wqy-microhei.ttc",
    "/usr/share/fonts/truetype/wqy/wqy-zenhei.ttc",
    "/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc",
    "/usr/share/fonts/opentype/noto/NotoSansCJKsc-Regular.otf",
    "/usr/share/fonts/truetype/noto/NotoSansCJK-Regular.ttc",
    "/usr/share/fonts/truetype/harmonyos/HarmonyOS_Sans_SC_Regular.ttf",
    "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
    NULL
};

static int add_face(const char* path)
{
    if (!path || !path[0] || g_face_count >= CW_MAX_FACES) return 0;
    struct stat st;
    if (stat(path, &st) != 0 || !S_ISREG(st.st_mode)) return 0;

    FT_Face f = NULL;
    if (FT_New_Face(g_lib, path, 0, &f) != 0 || !f) return 0;
    g_faces[g_face_count].face = f;
    g_faces[g_face_count].px = 0;
    g_face_count++;
    return 1;
}

/* 兜底：在字体目录里找第一个能加载的 .ttf/.ttc（不追求覆盖范围）。 */
static int scan_dir_for_font(const char* dir, int depth)
{
    if (depth > 3 || g_face_count >= CW_MAX_FACES) return 0;
    DIR* d = opendir(dir);
    if (!d) return 0;
    struct dirent* e;
    int added = 0;
    while (!added && (e = readdir(d)) != NULL) {
        if (e->d_name[0] == '.') continue;
        char path[1024];
        snprintf(path, sizeof(path), "%s/%s", dir, e->d_name);
        struct stat st;
        if (stat(path, &st) != 0) continue;
        if (S_ISDIR(st.st_mode)) {
            added = scan_dir_for_font(path, depth + 1);
        } else {
            size_t n = strlen(e->d_name);
            if (n > 4 && (strcasecmp(e->d_name + n - 4, ".ttf") == 0
                          || strcasecmp(e->d_name + n - 4, ".ttc") == 0
                          || strcasecmp(e->d_name + n - 4, ".otf") == 0)) {
                if (add_face(path)) {
                    if (getenv("CW_DEBUG_FONT")) fprintf(stderr, "[cangwu] font scanned: %s\n", path);
                    added = 1;
                }
            }
        }
    }
    closedir(d);
    return added;
}

static void load_faces(void)
{
    const char* env = getenv("CW_FONT");
    int env_loaded = 0;
    if (env && env[0]) {
        env_loaded = add_face(env);
        if (!env_loaded) fprintf(stderr, "[cangwu] CW_FONT not usable: %s\n", env);
    }
    for (int i = 0; k_candidates[i] && g_face_count < CW_MAX_FACES; ++i) {
        if (add_face(k_candidates[i]) && getenv("CW_DEBUG_FONT")) {
            fprintf(stderr, "[cangwu] font candidate: %s\n", k_candidates[i]);
        }
    }
    if (!env_loaded) {
        const char* home = getenv("HOME");
        if (home && home[0]) {
            char buf[1024];
            snprintf(buf, sizeof(buf), "%s/.fonts/HarmonyOS_Sans_SC_Medium.ttf", home);
            add_face(buf);
            snprintf(buf, sizeof(buf), "%s/.fonts", home);
            if (g_face_count == 0) scan_dir_for_font(buf, 0);
        }
    }
    if (g_face_count == 0) scan_dir_for_font("/usr/share/fonts", 0);
}

/* 把覆盖中文的 face 移到队首，作为主字体（度量/ascent 以它为准）。 */
static void promote_cjk_primary(void)
{
    for (int i = 0; i < g_face_count; ++i) {
        if (FT_Get_Char_Index(g_faces[i].face, CW_CJK_PROBE) != 0) {
            if (i == 0) return;
            text_face tmp = g_faces[0];
            g_faces[0] = g_faces[i];
            g_faces[i] = tmp;
            return;
        }
    }
}

int cw_text_init(void)
{
    pthread_mutex_lock(&g_mu);
    if (g_ready) { pthread_mutex_unlock(&g_mu); return 0; }
    if (FT_Init_FreeType(&g_lib) != 0) {
        pthread_mutex_unlock(&g_mu);
        fprintf(stderr, "[cangwu] FreeType init failed\n");
        return -1;
    }
    load_faces();
    promote_cjk_primary();
    if (g_face_count == 0) {
        FT_Done_FreeType(g_lib);
        g_lib = NULL;
        pthread_mutex_unlock(&g_mu);
        fprintf(stderr, "[cangwu] no usable font found; set CW_FONT to a .ttf/.ttc path\n");
        return -1;
    }
    if (getenv("CW_DEBUG_FONT")) {
        fprintf(stderr, "[cangwu] fonts: %d face(s), primary=%s\n", g_face_count,
                g_faces[0].face->family_name ? g_faces[0].face->family_name : "?");
    }
    g_ready = 1;
    pthread_mutex_unlock(&g_mu);
    return 0;
}

void cw_text_shutdown(void)
{
    pthread_mutex_lock(&g_mu);
    for (int i = 0; i < g_face_count; ++i) {
        if (g_faces[i].face) FT_Done_Face(g_faces[i].face);
        g_faces[i].face = NULL;
        g_faces[i].px = 0;
    }
    g_face_count = 0;
    if (g_lib) FT_Done_FreeType(g_lib);
    g_lib = NULL;
    g_ready = 0;
    pthread_mutex_unlock(&g_mu);
}

int cw_text_ready(void)
{
    return g_ready;
}

/* 调用方必须持有 g_mu */
static void face_set_px(text_face* f, int32_t px)
{
    if (!f || !f->face || px <= 0) return;
    if (f->px == px) return;
    if (FT_Set_Pixel_Sizes(f->face, 0, (FT_UInt)px) == 0) f->px = px;
}

/* 调用方必须持有 g_mu */
static FT_Face pick_face(uint32_t cp)
{
    for (int i = 0; i < g_face_count; ++i) {
        if (g_faces[i].face && FT_Get_Char_Index(g_faces[i].face, cp) != 0) {
            return g_faces[i].face;
        }
    }
    return g_face_count > 0 ? g_faces[0].face : NULL;
}

/* 调用方必须持有 g_mu */
static int32_t primary_ascent(int32_t px)
{
    if (g_face_count == 0) return 0;
    face_set_px(&g_faces[0], px);
    FT_Face f = g_faces[0].face;
    if (!f || !f->size) return px * 4 / 5;
    int32_t a = (int32_t)(f->size->metrics.ascender >> 6);
    return a > 0 ? a : px * 4 / 5;
}

int32_t cw_text_measure(int32_t px, const char* utf8)
{
    if (px <= 0 || !utf8) return 0;
    if (cw_text_init() != 0) return 0;

    int32_t pen = 0;
    pthread_mutex_lock(&g_mu);
    const char* p = utf8;
    while (*p) {
        uint32_t cp = 0;
        int n = cw_utf8_decode(p, &cp);
        if (n <= 0) break;
        p += n;
        if (cp == '\r') continue;
        if (cp == '\n' || cp == 0) break;
        FT_Face f = pick_face(cp);
        if (!f) continue;
        for (int i = 0; i < g_face_count; ++i) {
            if (g_faces[i].face == f) { face_set_px(&g_faces[i], px); break; }
        }
        if (FT_Load_Char(f, cp, FT_LOAD_DEFAULT) != 0) continue;
        pen += (int32_t)(f->glyph->advance.x >> 6);
    }
    pthread_mutex_unlock(&g_mu);
    return pen;
}

int32_t cw_text_ascent(int32_t px)
{
    if (px <= 0) return 0;
    if (cw_text_init() != 0) return 0;
    pthread_mutex_lock(&g_mu);
    int32_t a = primary_ascent(px);
    pthread_mutex_unlock(&g_mu);
    return a;
}

int32_t cw_text_line_height(int32_t px)
{
    if (px <= 0) return 0;
    if (cw_text_init() != 0) return 0;
    pthread_mutex_lock(&g_mu);
    if (g_face_count == 0) { pthread_mutex_unlock(&g_mu); return px; }
    face_set_px(&g_faces[0], px);
    int32_t lh = 0;
    FT_Face f = g_faces[0].face;
    if (f && f->size) lh = (int32_t)((f->size->metrics.ascender - f->size->metrics.descender) >> 6);
    if (lh <= 0) lh = px + px / 4;
    pthread_mutex_unlock(&g_mu);
    return lh;
}

static inline void blend_pixel(uint8_t* dst, uint32_t rgb, uint32_t a)
{
    if (a == 0) return;
    uint32_t inv = 255u - a;
    uint32_t sb = rgb & 0xFFu, sg = (rgb >> 8) & 0xFFu, sr = (rgb >> 16) & 0xFFu;
    dst[0] = (uint8_t)((dst[0] * inv + sb * a + 127u) / 255u);
    dst[1] = (uint8_t)((dst[1] * inv + sg * a + 127u) / 255u);
    dst[2] = (uint8_t)((dst[2] * inv + sr * a + 127u) / 255u);
    dst[3] = 255u;
}

int32_t cw_text_draw_clip(uint8_t* pixels, int32_t stride, int32_t w, int32_t h,
                          int32_t px, int32_t x, int32_t y_top,
                          const char* utf8, uint32_t rgb,
                          int32_t cx0, int32_t cy0, int32_t cx1, int32_t cy1){
    if (!pixels || !utf8 || px <= 0 || w <= 0 || h <= 0) return 0;
    if (cw_text_init() != 0) return 0;

    int32_t pen = 0;
    pthread_mutex_lock(&g_mu);
    int32_t ascent = primary_ascent(px);
    int32_t base_y = y_top + ascent;

    const char* p = utf8;
    while (*p) {
        uint32_t cp = 0;
        int n = cw_utf8_decode(p, &cp);
        if (n <= 0) break;
        p += n;
        if (cp == '\r') continue;
        if (cp == '\n' || cp == 0) break;

        FT_Face f = pick_face(cp);
        if (!f) continue;
        for (int i = 0; i < g_face_count; ++i) {
            if (g_faces[i].face == f) { face_set_px(&g_faces[i], px); break; }
        }
        if (FT_Load_Char(f, cp, FT_LOAD_RENDER) != 0) continue;

        FT_GlyphSlot g = f->glyph;
        int32_t gx = x + pen + g->bitmap_left;
        int32_t gy = base_y - g->bitmap_top;
        if (g->bitmap.width && g->bitmap.rows) {
            for (uint32_t row = 0; row < g->bitmap.rows; ++row) {
                int32_t dy = gy + (int32_t)row;
                if (dy < 0 || dy >= h) continue;
                const uint8_t* src = g->bitmap.buffer + row * g->bitmap.pitch;
                uint8_t* dst = pixels + (size_t)dy * (size_t)stride;
                for (uint32_t col = 0; col < g->bitmap.width; ++col) {
                    int32_t dx = gx + (int32_t)col;
                    if (dx < 0 || dx >= w) continue;
                    if (cx0 >= 0 && (dx < cx0 || dx >= cx1 || dy < cy0 || dy >= cy1)) {
                        continue;   /* 帧内裁剪：滚动容器边界上的半行 */
                    }
                    blend_pixel(dst + (size_t)dx * 4u, rgb, src[col]);
                }
            }
        }
        pen += (int32_t)(g->advance.x >> 6);
    }
    pthread_mutex_unlock(&g_mu);
    return pen;
}

int32_t cw_text_draw(uint8_t* pixels, int32_t stride, int32_t w, int32_t h,
                     int32_t px, int32_t x, int32_t y_top,
                     const char* utf8, uint32_t rgb)
{
    return cw_text_draw_clip(pixels, stride, w, h, px, x, y_top, utf8, rgb, -1, -1, -1, -1);
}
