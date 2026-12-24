/* One C application for a browser canvas, an interactive native window
 * and an offscreen integration check. No platform code in update(). */
#include "viewport_runtime.h"
#ifndef __wasm__
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CHECK(test) do { if (!(test)) { fprintf(stderr, "check failed at %d (%s)\n", __LINE__, #test); return -1; } } while (0)
#else
#define CHECK(test) do { if (!(test)) return -__LINE__; } while (0)
#endif
#define COUNT(a) (sizeof(a) / sizeof((a)[0]))
#define BYTES(s) { (const uint8_t *)(s), sizeof(s) - 1 }

typedef struct {
    VpUi *ui;
    char *title;
    int bars, show, ready, selected;
} Panel;

static int same(VpBytes b, const char *s) {
    for (size_t i = 0; i < b.len; ++i)
        if (!s[i] || b.ptr[i] != (uint8_t)s[i]) return 0;
    return !s[b.len];
}

/* Build from current app data using stable IDs. Layout copies the label.
 * The caller owns the editable string between frames. */
static int32_t update(void *user, const VpView *view, const VpEvent *event, VpFrame *frame) {
    Panel *app = (Panel *)user;
    VpUi *ui = app->ui;
    VpResult result = {0};
    if (app->ready) {
        CHECK(!vp_ui_event(ui, event, &result));
        if (result.edited == 4) {
            char *next = (char *)vp_alloc(result.value.len + 1);
            CHECK(next);
            for (size_t i = 0; i < result.value.len; ++i) next[i] = (char)result.value.ptr[i];
            next[result.value.len] = '\0';
            vp_free(app->title);
            app->title = next;
        }
        if (result.adjusted == 13) app->bars = (int)result.number;
        if (same(result.action, "bars.add")) app->bars++;
        if (same(result.action, "bars.show")) app->show = !app->show;
        if (same(result.action, "bars.reset")) {
            app->bars = 3;
            app->selected = 0;
        }
        if (same(result.action, "bars.select")) {
            int which = (int)result.activated - 100;
            app->selected = which == app->selected ? 0 : which;
        }
        if (app->selected > app->bars) app->selected = 0;
    }
    VpRule rules[] = {
        { .axis = VP_HEIGHT, .source = VP_NATURAL, .bound = VP_AT_LEAST, .other_id = 4 },
    };
    const char *counts[] = { "", "1", "2", "3", "4", "5", "6", "7", "8", "9", "10", "11", "12" };
    VpNode nodes[] = {
        { .id = 1, .kind = VP_COLUMN, .gap = 14, .padding_x = 18, .padding_y = 18 },
        { .id = 2, .parent = 1, .kind = VP_HEADING, .label = "Bar chart", .size = 19 },
        { .id = 3, .parent = 1, .kind = VP_ROW, .flags = VP_CENTER, .gap = 10 },
        { .id = 4, .parent = 3, .kind = VP_FIELD, .label = "Title", .value = app->title,
          .placeholder = "Chart title", .flex = 1 },
        { .id = 5, .parent = 3, .kind = VP_BUTTON, .flags = VP_PRIMARY | (app->bars >= 12 ? VP_DISABLED : 0),
          .label = "Add bar", .action = "bars.add", .rules = rules, .rule_count = COUNT(rules) },
        { .id = 6, .parent = 3, .kind = VP_BUTTON, .label = "Reset", .action = "bars.reset" },
        { .id = 9, .parent = 1, .kind = VP_ROW, .flags = VP_CENTER, .gap = 12 },
        { .id = 7, .parent = 9, .kind = VP_CHECKBOX, .label = "Show chart", .action = "bars.show",
          .flags = app->show ? VP_CHECKED : 0 },
        { .id = 13, .parent = 9, .kind = VP_SLIDER, .label = "Number of bars", .flex = 1,
          .range_min = 1, .range_max = 12, .range_value = (float)app->bars },
        { .id = 14, .parent = 9, .kind = VP_STATUS, .label = counts[app->bars],
          .width = 22, .flags = VP_BOLD | VP_CENTER },
        { .id = 8, .parent = 1, .kind = VP_SURFACE, .label = "Chart", .description = app->title, .flex = 1 },
    };
    CHECK(!vp_ui_layout(ui, nodes, COUNT(nodes), view->width, view->height, view->scale, 0));
    VpRect box;
    CHECK(!vp_ui_bounds(ui, 8, &box));
    if (app->show && box.width > 64 && box.height > 70) {
        /* One semantic object per bar. A bar may use many draw calls. */
        const char *names[] = {"Bar 1", "Bar 2", "Bar 3", "Bar 4", "Bar 5", "Bar 6",
                               "Bar 7", "Bar 8", "Bar 9", "Bar 10", "Bar 11", "Bar 12"};
        VpRect paper = { 0, 0, box.width, box.height };
        VpRect text = { 16, 12, box.width - 32, 24 };
        CHECK(!vp_ui_draw(ui, 8, paper, "#e8eef6", NULL, 8));
        CHECK(!vp_ui_draw(ui, 8, text, "#1c3650", app->title, 15));
        CHECK(!vp_ui_line(ui, 8, 14, box.height - 14, box.width - 14, box.height - 14, 1, "#8499b4"));
        float step = (box.width - 32) / app->bars;
        for (int i = 0; i < app->bars; ++i) {
            float height = (box.height - 64) * (3 + (i * 7) % 10) / 12;
            VpRect bar = { 16 + i * step, box.height - 16 - height, step * .78f, height };
            int selected = app->selected == i + 1;
            VpNode object = { .id = (uint32_t)(101 + i), .kind = VP_BUTTON, .label = names[i],
                              .action = "bars.select", .description = counts[3 + (i * 7) % 10],
                              .flags = VP_TOGGLE | (selected ? VP_SELECTED : 0) };
            CHECK(!vp_ui_draw(ui, 8, bar, selected ? "#087865" : "#3155c9", NULL, 3));
            if (selected) {
                VpRect tip = { bar.x, bar.y - 21, bar.width, 20 };
                CHECK(!vp_ui_draw(ui, 8, tip, "#065f52", object.description, 14));
            }
            CHECK(!vp_ui_object(ui, 8, bar, &object));
        }
    }
    CHECK(!vp_ui_frame(ui, frame));
    app->ready = 1;
    return (int32_t)result.handled;
}

static void destroy(void *user) {
    Panel *app = (Panel *)user;
    vp_ui_free(app->ui);
    vp_free(app->title);
    vp_free(app);
}

/* One owned state per mount, without libc or global variables. */
int32_t vp_web_open(const VpTextTable *text, VpClient *out) {
    Panel *app = (Panel *)vp_alloc(sizeof(Panel));
    if (!app) return -1;
    const char initial[] = "Weekly totals";
    *app = (Panel){.ui = vp_ui_new(VP_ABI_VERSION, text), .bars = 3, .show = 1};
    app->title = (char *)vp_alloc(sizeof(initial));
    if (!app->ui || !app->title) {
        destroy(app);
        return -1;
    }
    for (size_t i = 0; i < sizeof(initial); ++i) app->title[i] = initial[i];
    *out = (VpClient){.user = app, .update = update, .destroy = destroy};
    return 0;
}

#ifndef __wasm__
/* Drive the same callback without a window manager. */
static int check_panel(Panel *app) {
    VpView view = {640, 400, 1};
    VpFrame frame;
    VpEvent layout = {.kind = BYTES("layout")};
    CHECK(update(app, &view, &layout, &frame) == 0);
    CHECK(frame.scene.rect_count && frame.scene.glyph_count && frame.state.len);
    VpDevice *device = vp_device_new(640, 400, VP_AUTO);
    CHECK(device);
    CHECK(!vp_device_render(device, &frame.scene));
    size_t n = 640 * 400 * 4;
    uint8_t *before = (uint8_t *)malloc(n), *after = (uint8_t *)malloc(n);
    CHECK(before && after);
    CHECK(!vp_device_read(device, before, n));
    VpEvent events[] = {
        {.kind = BYTES("focus"), .target = 4},
        {.kind = BYTES("key"), .text = BYTES("a"), .modifiers = VP_CTRL},
        {.kind = BYTES("paste"), .text = BYTES("Summer totals")},
        {.kind = BYTES("click"), .target = 5},
    };
    for (size_t i = 0; i < COUNT(events); ++i) CHECK(update(app, &view, &events[i], &frame) == 1);
    CHECK(!strcmp(app->title, "Summer totals") && app->bars == 4);
    /* Switching windows keeps the field. Leaving it keeps its history. */
    VpEvent away[] = {
        {.kind = BYTES("focus"), .target = 4},
        {.kind = BYTES("inactive")},
        {.kind = BYTES("text"), .text = BYTES("!")},
        {.kind = BYTES("blur")},
        {.kind = BYTES("focus"), .target = 4},
        {.kind = BYTES("key"), .text = BYTES("z"), .modifiers = VP_CTRL},
    };
    for (size_t i = 0; i < COUNT(away); ++i) CHECK(update(app, &view, &away[i], &frame) == 1);
    CHECK(!strcmp(app->title, "Summer totals"));
    CHECK(!vp_device_render(device, &frame.scene));
    CHECK(!vp_device_read(device, after, n));
    CHECK(memcmp(before, after, n));
    free(before);
    free(after);
    VpRect bar;
    CHECK(!vp_ui_bounds(app->ui, 102, &bar));
    VpEvent click_bar = {.kind = BYTES("click"), .x = bar.x + 2, .y = bar.y + 2};
    CHECK(update(app, &view, &click_bar, &frame) == 1 && app->selected == 2);
    VpEvent adjust = {.kind = BYTES("adjust"), .target = 13, .x = 12};
    CHECK(update(app, &view, &adjust, &frame) == 1 && app->bars == 12);
    CHECK(update(app, &view, &events[3], &frame) == 0 && app->bars == 12);
    VpRect area = {20, 70, 180, 100};
    VpNode menu[] = {
        {.id = 10, .kind = VP_LISTBOX, .label = "Series"},
        {.id = 11, .parent = 10, .kind = VP_OPTION, .label = "Summer"},
    };
    CHECK(!vp_ui_overlay(app->ui, menu, COUNT(menu), area, 1));
    CHECK(!vp_ui_frame(app->ui, &frame));
    CHECK(frame.scene.layer_count >= 2);
    VpResult result;
    VpEvent reset = {.kind = BYTES("click"), .target = 6};
    CHECK(!vp_ui_event(app->ui, &reset, &result) && !result.activated);
    CHECK(!vp_device_resize(device, 320, 200));
    CHECK(vp_device_resize(device, 0, 0) < 0);
    vp_device_free(device);
    puts("PASS  C layout, text, input, modal layer, GPU draw and RGBA readback");
    return 0;
}

int main(int argc, char **argv) {
    if (vp_runtime_version() != VP_ABI_VERSION) return 1;
    VpTextTable table;
    VpText *text = vp_text_new(&table);
    if (!text) return 1;
    VpClient client = {0};
    if (vp_web_open(&table, &client)) { vp_text_free(text); return 1; }
    Panel *app = (Panel *)client.user;
    int status;
    if (argc == 2 && !strcmp(argv[1], "--check")) {
        status = check_panel(app);
    } else {
        VpWindow options = {.title = "Viewport C example", .width = 640, .height = 400};
        if (argc == 2 && !strcmp(argv[1], "--smoke")) options.frame_limit = 3;
        status = vp_window_run(&options, client.update, client.user);
    }
    if (status < 0) fprintf(stderr, "%s %s\n", vp_ui_error(app->ui), vp_runtime_error());
    client.destroy(client.user);
    vp_text_free(text);
    return status < 0;
}
#endif
