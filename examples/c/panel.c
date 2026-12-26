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
    int bars, show, selected, about;
    /* From the last frame, for the check below. */
    uint32_t field, add, reset, slider, chart;
} Panel;

static const char *const counts[] = { "", "1", "2", "3", "4", "5", "6", "7", "8", "9", "10", "11", "12" };
static const char *const names[] = { "Bar 1", "Bar 2", "Bar 3", "Bar 4", "Bar 5", "Bar 6",
                                     "Bar 7", "Bar 8", "Bar 9", "Bar 10", "Bar 11", "Bar 12" };

static void set_title(Panel *app, VpBytes text) {
    char *next = (char *)vp_alloc(text.len + 1);
    if (!next) return;
    for (size_t i = 0; i < text.len; ++i) next[i] = (char)text.ptr[i];
    next[text.len] = '\0';
    vp_free(app->title);
    app->title = next;
}

/* An app's own control, made of basic elements: a color sample to click.
 * The "@" colors follow the theme and react to the pointer. */
static int swatch(VpUi *ui, const char *key, const char *name, const char *color, int selected) {
    uint32_t id = vp_open(ui, key, &(VpNode){ .kind = VP_ROW, .label = name, .width = 32, .height = 32, .padding_x = 6,
        .padding_y = 6, .radius = 6, .background = "@item", .border = selected ? "@accent" : "@border",
        .flags = VP_ACTIVATABLE | VP_TOGGLE | (selected ? VP_SELECTED : 0) });
    vp_add(ui, NULL, &(VpNode){ .kind = VP_ROW, .flex = 1, .radius = 3, .background = color });
    vp_close(ui);
    return vp_clicked(ui, id);
}

/* Components compose like functions. This one keeps its own state. */
static const char *swatches(VpUi *ui) {
    static const char *const names[] = { "Blue", "Red", "Purple" }, *const colors[] = { "#3155c9", "#b3402e", "#7a3fb0" };
    size_t none = 0, *at = (size_t *)vp_state(ui, "color", sizeof(size_t));
    if (!at) at = &none;
    vp_open(ui, "colors", &(VpNode){ .kind = VP_ROW, .label = "Bar color", .gap = 4 });
    for (size_t i = 0; i < COUNT(names); ++i)
        if (swatch(ui, names[i], names[i], colors[i], *at == i)) *at = i;
    vp_close(ui);
    return colors[*at];
}

/* The whole interface. Runs again if something below used the event. */
static const char *build(Panel *app) {
    VpUi *ui = app->ui;
    VpBytes text;
    float number;
    vp_open(ui, "page", &(VpNode){ .kind = VP_COLUMN, .flex = 1, .gap = 14, .padding_x = 18, .padding_y = 18 });
    vp_open(ui, NULL, &(VpNode){ .kind = VP_ROW, .flags = VP_CENTER, .gap = 8 });
    vp_add(ui, "logo", &(VpNode){ .kind = VP_PICTURE, .label = "Logo", .picture = 1, .width = 24, .radius = 6 });
    vp_add(ui, NULL, &(VpNode){ .kind = VP_HEADING, .label = "Bar chart", .size = 19 });
    vp_close(ui);

    vp_open(ui, NULL, &(VpNode){ .kind = VP_ROW, .flags = VP_CENTER, .gap = 10 });
    app->field = vp_add(ui, "title", &(VpNode){ .kind = VP_FIELD, .label = "Title", .value = app->title, .placeholder = "Chart title", .flex = 1 });
    if (vp_edited(ui, app->field, &text)) set_title(app, text);
    /* As tall as the field, whatever its font. */
    VpRule rule = { .axis = VP_HEIGHT, .source = VP_NATURAL, .bound = VP_AT_LEAST, .other_id = app->field };
    app->add = vp_add(ui, "add", &(VpNode){ .kind = VP_BUTTON, .flags = VP_PRIMARY | (app->bars >= 12 ? VP_DISABLED : 0),
        .label = "Add bar", .action = "bars.add", .rules = &rule, .rule_count = 1 });
    if (vp_clicked(ui, app->add)) app->bars++;
    app->reset = vp_add(ui, "reset", &(VpNode){ .kind = VP_BUTTON, .label = "Reset", .action = "bars.reset" });
    if (vp_clicked(ui, app->reset)) {
        app->bars = 3;
        app->selected = 0;
    }
    vp_tooltip(ui, app->reset, "Back to three bars");
    static const VpItem more[] = { { .label = "Fewest bars", .shortcut = "mod+1" }, { .label = "Most bars", .shortcut = "mod+2" }, { .label = "About" } };
    switch (vp_menu(ui, "more", "More", more, COUNT(more))) {
        case 0: app->bars = 1; break;
        case 1: app->bars = 12; break;
        case 2: app->about = 1; break;
    }
    vp_close(ui);

    vp_open(ui, NULL, &(VpNode){ .kind = VP_ROW, .flags = VP_CENTER, .gap = 12 });
    if (vp_clicked(ui, vp_add(ui, "show", &(VpNode){ .kind = VP_CHECKBOX, .label = "Show chart", .flags = app->show ? VP_CHECKED : 0 })))
        app->show = !app->show;
    app->slider = vp_add(ui, "bars", &(VpNode){ .kind = VP_SLIDER, .label = "Number of bars", .flex = 1,
        .range_min = 1, .range_max = 12, .range_value = (float)app->bars });
    if (vp_adjusted(ui, app->slider, &number)) app->bars = (int)number;
    vp_add(ui, NULL, &(VpNode){ .kind = VP_STATUS, .label = counts[app->bars], .width = 22, .flags = VP_BOLD | VP_CENTER });
    const char *color = swatches(ui);
    vp_close(ui);

    for (int i = 0; i < app->bars; ++i)
        if (app->chart && vp_clicked(ui, vp_object_id(ui, app->chart, (uint64_t)i)))
            app->selected = app->selected == i + 1 ? 0 : i + 1;
    if (app->selected > app->bars) app->selected = 0;

    vp_open(ui, NULL, &(VpNode){ .kind = VP_ROW, .flex = 1, .gap = 12 });
    vp_open(ui, NULL, &(VpNode){ .kind = VP_COLUMN, .width = 90 });
    VpList list = { .name = "Bars", .count = (size_t)app->bars, .row_height = 36 };
    vp_list(ui, "list", &list);
    for (size_t i = list.first; i < list.end; ++i) {
        static const VpItem about_bar[] = { { .label = "End with this bar" }, { .label = "Remove all others", .shortcut = "Delete" } };
        uint32_t row = vp_list_row(ui, &list, i, i);
        if (vp_clicked(ui, vp_add(ui, "pick", &(VpNode){ .kind = VP_BUTTON, .label = names[i], .flex = 1,
                .flags = VP_TOGGLE | (app->selected == (int)i + 1 ? VP_SELECTED : 0) })))
            app->selected = app->selected == (int)i + 1 ? 0 : (int)i + 1;
        switch (vp_context_menu(ui, row, names[i], about_bar, COUNT(about_bar))) {
            case 0: app->bars = (int)i + 1; break;
            case 1: app->bars = 1; break;
        }
        vp_close(ui);
    }
    vp_list_close(ui, &list);
    vp_close(ui);
    if (app->about) {
        uint32_t box = vp_dialog(ui, "about", "About this chart", 300);
        vp_add(ui, NULL, &(VpNode){ .kind = VP_TEXT, .label = "An example of the C interface. The bars show made-up numbers." });
        vp_open(ui, NULL, &(VpNode){ .kind = VP_ROW });
        vp_add(ui, NULL, &(VpNode){ .kind = VP_ROW, .flex = 1 });
        if (vp_button(ui, "close", "Close")) app->about = 0;
        vp_close(ui);
        if (vp_dismissed(ui, box)) app->about = 0;
        vp_close(ui);
    }
    app->chart = vp_add(ui, "chart", &(VpNode){ .kind = VP_SURFACE, .label = "Chart", .description = app->title, .flex = 1 });
    vp_close(ui);
    vp_close(ui);
    return color;
}

static int32_t update(void *user, const VpView *view, const VpEvent *event, VpFrame *frame) {
    Panel *app = (Panel *)user;
    VpUi *ui = app->ui;
    const char *color = "";
    int32_t more;
    CHECK(!vp_begin(ui, event, view->width, view->height, view->scale, 0));
    while ((more = vp_next(ui)) > 0) color = build(app);
    CHECK(!more);
    VpRect box;
    CHECK(!vp_ui_bounds(ui, app->chart, &box));
    if (app->show && box.width > 64 && box.height > 70) {
        /* One semantic object per bar. A bar may use many draw calls. */
        VpRect paper = { 0, 0, box.width, box.height };
        VpRect text = { 16, 12, box.width - 32, 24 };
        CHECK(!vp_ui_draw(ui, app->chart, paper, "#e8eef6", NULL, 8));
        CHECK(!vp_ui_draw(ui, app->chart, text, "#1c3650", app->title, 15));
        CHECK(!vp_ui_line(ui, app->chart, 14, box.height - 14, box.width - 14, box.height - 14, 1, "#8499b4"));
        float step = (box.width - 32) / app->bars;
        for (int i = 0; i < app->bars; ++i) {
            float height = (box.height - 64) * (3 + (i * 7) % 10) / 12;
            VpRect bar = { 16 + i * step, box.height - 16 - height, step * .78f, height };
            int selected = app->selected == i + 1;
            VpNode object = { .id = vp_object_id(ui, app->chart, (uint64_t)i), .kind = VP_BUTTON, .label = names[i],
                              .description = counts[3 + (i * 7) % 10], .flags = VP_TOGGLE | (selected ? VP_SELECTED : 0) };
            CHECK(!vp_ui_draw(ui, app->chart, bar, selected ? "#087865" : color, NULL, 3));
            if (selected) {
                VpRect tip = { bar.x, bar.y - 21, bar.width, 20 };
                CHECK(!vp_ui_draw(ui, app->chart, tip, "#065f52", object.description, 14));
            }
            CHECK(!vp_ui_object(ui, app->chart, bar, &object));
        }
    }
    CHECK(!vp_ui_frame(ui, frame));
    return vp_handled(ui);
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
    /* A picture from elsewhere would be decoded first. This is three bars. */
    static uint8_t logo[48 * 48 * 4];
    for (int i = 0; i < 48 * 48; ++i) {
        int x = i % 48, y = i / 48, bar = x / 16, ink = x % 16 > 3 && y > 34 - 12 * bar && y < 44;
        logo[i * 4] = ink ? 255 : 24;
        logo[i * 4 + 1] = ink ? 255 : 120;
        logo[i * 4 + 2] = ink ? 255 : 110;
        logo[i * 4 + 3] = 255;
    }
    if (vp_picture(app->ui, 1, 48, 48, logo)) {
        destroy(app);
        return -1;
    }
    *out = (VpClient){.user = app, .update = update, .destroy = destroy};
    return 0;
}

#ifndef __wasm__
/* The library's own components, reached from C. */
static int check_library(const VpTextTable *table) {
    VpUi *ui = vp_ui_new(VP_ABI_VERSION, table);
    CHECK(ui);
    const char *pages[] = {"Plan", "Walls"};
    size_t page = 0;
    double height = 96;
    uint32_t tab = 0, box = 0;
    VpEvent events[] = {
        {.kind = BYTES("layout")},
        {.kind = BYTES("key"), .text = BYTES("Tab")},
        {.kind = BYTES("key"), .text = BYTES("ArrowRight")},
        {.kind = BYTES("key"), .text = BYTES("Tab")},
        {.kind = BYTES("replace"), .text = BYTES("101")},
        {.kind = BYTES("key"), .text = BYTES("ArrowUp")},
    };
    for (size_t i = 0; i < COUNT(events); ++i) {
        CHECK(!vp_begin(ui, &events[i], 300, 200, 1, 0));
        while (vp_next(ui) > 0) {
            page = vp_tabs(ui, "pages", "Pages", pages, 2, page);
            height = vp_number(ui, "height", "Height", height, 0, 200, 1, 0);
        }
        VpFrame frame;
        CHECK(!vp_ui_frame(ui, &frame));
    }
    CHECK(page == 1 && height == 102);
    /* Motion runs the app only where it asked, and a stroke has every point. */
    float dots[] = {12, 10, 3, 15, 10, 1};
    VpEvent moves[] = {
        {.kind = BYTES("layout"), .time = 1},
        {.kind = BYTES("move"), .x = 290, .y = 190, .time = 2},
        {.kind = BYTES("move"), .x = 291, .y = 190, .time = 3},
        {.kind = BYTES("down"), .x = 10, .y = 10, .time = 10},
        {.kind = BYTES("move"), .x = 15, .y = 10, .time = 20, .data = {(const uint8_t *)dots, sizeof(dots)}},
    };
    size_t builds[COUNT(moves)] = {0}, dotted = 0;
    float far = 0, by[2] = {0};
    for (size_t i = 0; i < COUNT(moves); ++i) {
        CHECK(!vp_begin(ui, &moves[i], 300, 200, 1, 0));
        while (vp_next(ui) > 0) {
            ++builds[i];
            uint32_t pad = vp_add(ui, "pad", &(VpNode){.kind = VP_SURFACE, .label = "Pad", .height = 100});
            const VpPoint *points;
            size_t n = vp_stroke(ui, pad, 0, &points);
            dotted += n;
            if (n) far = points[n - 1].x;
            vp_dragged(ui, pad, by);
        }
        VpFrame frame;
        CHECK(!vp_ui_frame(ui, &frame));
        CHECK(frame.same == (i == 1 || i == 2) && (frame.same || frame.state.len));
    }
    CHECK(builds[0] && !builds[1] && !builds[2] && builds[3] && builds[4]);
    CHECK(dotted == 3 && far == 15 && by[0] == 5);
    /* A mistake is an error from vp_next, never a crash. */
    CHECK(!vp_begin(ui, NULL, 300, 200, 1, 0));
    while (vp_next(ui) > 0) {
        tab = vp_add(ui, "same", &(VpNode){.kind = VP_TEXT, .label = "x"});
        box = vp_add(ui, "same", &(VpNode){.kind = 99});
    }
    CHECK(tab && !box && !strcmp(vp_ui_error(ui), "UnknownNodeKind"));
    CHECK(!vp_clicked(ui, tab) && !vp_state(ui, "late", 4));
    vp_ui_free(ui);
    return 0;
}

/* Text styles, wrapping, shadows, scrolling and passwords, down to pixels. */
static const char *find(const VpFrame *frame, const char *text) {
    size_t n = strlen(text);
    for (size_t i = 0; i + n <= frame->state.len; ++i)
        if (!memcmp(frame->state.ptr + i, text, n)) return (const char *)frame->state.ptr + i;
    return NULL;
}

/* Reads the hours from "h:mm", as an app's own format. */
static size_t write_time(const void *context, char *buffer, size_t size, double value) {
    (void)context;
    int minutes = (int)(value * 60 + .5);
    return (size_t)snprintf(buffer, size, "%d:%02d", minutes / 60, minutes % 60);
}
static int32_t read_time(const void *context, const char *text, size_t length, double *value) {
    (void)context;
    char copy[16];
    int h, m;
    if (length >= sizeof copy) return 0;
    memcpy(copy, text, length);
    copy[length] = 0;
    if (sscanf(copy, "%d:%d", &h, &m) != 2 || m > 59) return 0;
    *value = h + m / 60.;
    return 1;
}

/* A form with two pages: OK finds the problem on the one that is not shown. */
static int check_form(const VpTextTable *table) {
    static const VpFormat clock = {.write = write_time, .read = read_time, .problem = "Not a time"};
    static const char *const pages[] = {"First", "Second"};
    VpUi *ui = vp_ui_new(VP_ABI_VERSION, table);
    CHECK(ui);
    double length = 102.5, hours = 1.5;
    uint32_t color = 0x336699ff;
    int answers[3] = {0};
    static const struct { VpEvent event; int ok, second; double length; } steps[] = {
        {{.kind = BYTES("layout")}, 0, 0, 102.5},
        {{.kind = BYTES("key"), .text = BYTES("Tab")}, 0, 0, 102.5},
        {{.kind = BYTES("key"), .text = BYTES("Tab")}, 0, 0, 102.5},
        {{.kind = BYTES("replace"), .text = BYTES("20'"), .a = 0, .b = 9}, 0, 0, 240},
        {{.kind = BYTES("key"), .text = BYTES("Enter")}, 0, 1, 240},
        {{.kind = BYTES("replace"), .text = BYTES("2:15"), .a = 0, .b = 4}, 0, 1, 240},
        {{.kind = BYTES("key"), .text = BYTES("Enter")}, 1, 1, 240},
    };
    for (size_t i = 0; i < sizeof steps / sizeof *steps; ++i) {
        uint32_t second = 0;
        CHECK(!vp_begin(ui, &steps[i].event, 400, 300, 1, 0));
        while (vp_next(ui) > 0) {
            second = 0;
            VpForm *form = vp_form(ui, "form");
            vp_form_tabs(form, "Pages", pages, 2);
            if (vp_form_page(form, 0)) {
                vp_form_row(form, "Length", "Of the wall", 0);
                length = vp_number_as(ui, "length", &(VpNumber){.value = length, .format = &vp_feet_inches});
                vp_form_row_end(form);
                vp_form_row(form, "Color", NULL, 0);
                color = vp_color(ui, "color", NULL, color, 0, 0);
                vp_form_row_end(form);
                vp_form_page_end(form);
            }
            if (vp_form_page(form, 1)) {
                vp_form_row(form, "Time", NULL, 0);
                hours = vp_number_as(ui, "time", &(VpNumber){.value = hours, .max = 24, .format = &clock});
                if (hours < 2) vp_form_flaw(form, "Too early");
                second = 1;
                vp_form_row_end(form);
                vp_form_page_end(form);
            }
            answers[vp_form_done(form, "OK", "Cancel")]++;
        }
        VpFrame frame;
        CHECK(!vp_ui_frame(ui, &frame));
        CHECK(answers[VP_OK] == steps[i].ok && second == (uint32_t)steps[i].second && length == steps[i].length);
        CHECK(!answers[VP_CANCEL] && color == 0x336699ff);
        if (i == 0) CHECK(find(&frame, "8' 6 1/2"));
        if (i == 4) CHECK(find(&frame, "Too early") && find(&frame, "1:30"));
    }
    CHECK(hours == 2.25);
    vp_ui_free(ui);
    return 0;
}

/* A table: move by cell, change a number, and sort from the header. */
static int check_table(const VpTextTable *table) {
    static const VpColumn columns[] = {
        {.title = "Name", .flex = 1, .min = 100},
        {.title = "Hidden", .flags = VP_COLUMN_HIDDEN},
        {.title = "Height", .width = 90, .flags = VP_COLUMN_RIGHT},
    };
    VpUi *ui = vp_ui_new(VP_ABI_VERSION, table);
    CHECK(ui);
    double heights[1000];
    for (size_t i = 0; i < 1000; ++i) heights[i] = (double)(i + 90);
    size_t selected = VP_NONE, sort = VP_NONE, most = 0;
    static const VpEvent steps[] = {
        {.kind = BYTES("layout")},
        {.kind = BYTES("key"), .text = BYTES("Tab")},
        {.kind = BYTES("key"), .text = BYTES("ArrowDown")},
        {.kind = BYTES("key"), .text = BYTES("ArrowRight")},
        {.kind = BYTES("key"), .text = BYTES("Enter")},
        {.kind = BYTES("replace"), .text = BYTES("8'"), .a = 0, .b = 5},
        {.kind = BYTES("key"), .text = BYTES("Enter")},
        {.kind = BYTES("key"), .text = BYTES("ArrowUp")},
        {.kind = BYTES("key"), .text = BYTES("ArrowUp")},
        {.kind = BYTES("key"), .text = BYTES("Enter")},
    };
    VpFrame frame;
    for (size_t step = 0; step < sizeof steps / sizeof *steps; ++step) {
        CHECK(!vp_begin(ui, &steps[step], 400, 300, 1, 0));
        while (vp_next(ui) > 0) {
            VpTable t = {.name = "Walls", .columns = columns, .column_count = 3, .count = 1000, .sort = sort, .current = VP_NONE};
            vp_table(ui, "walls", &t);
            most = t.end - t.first > most ? t.end - t.first : most;
            for (size_t i = t.first; i < t.end; ++i) {
                vp_table_row(&t, i, i, i == selected);
                for (size_t s = 0; s < t.shown_count; ++s) {
                    CHECK(t.shown[s] != 1);
                    if (t.shown[s] == 0) vp_cell_text(&t, 0, "Wall");
                    else heights[i] = vp_cell_number(&t, 2, &(VpNumber){.value = heights[i], .format = &vp_feet_inches});
                }
                vp_table_row_end(&t);
            }
            VpTableDone done;
            vp_table_done(&t, &done);
            if (done.pick) selected = done.first;
            if (done.sort != VP_NONE) sort = done.sort;
        }
        CHECK(!vp_ui_frame(ui, &frame));
        if (step == 3) CHECK(selected == 1 && find(&frame, "7' 7"));
        if (step == 5) CHECK(heights[1] == 91);
        if (step == 6) CHECK(heights[1] == 96);
    }
    CHECK(sort == 2 && selected == 0 && most < 12);
    CHECK(find(&frame, "\"rows\":1001") && find(&frame, "ascending"));
    vp_ui_free(ui);
    return 0;
}

static int check_outline(const VpTextTable *table) {
    static const VpColumn columns[] = {{.title = "Name", .flex = 1}};
    VpUi *ui = vp_ui_new(VP_ABI_VERSION, table);
    CHECK(ui);
    static const VpEvent steps[] = {
        {.kind = BYTES("layout")},
        {.kind = BYTES("key"), .text = BYTES("Tab")},
        {.kind = BYTES("key"), .text = BYTES("ArrowRight")},
        {.kind = BYTES("key"), .text = BYTES("ArrowLeft")},
    };
    uint32_t open = 0;
    for (size_t step = 0; step < sizeof steps / sizeof *steps; ++step) {
        CHECK(!vp_begin(ui, &steps[step], 400, 300, 1, 0));
        while (vp_next(ui) > 0) {
            VpOutline outline[] = {{.branch = 1, .open = open}, {.level = 1}};
            VpTable t = {.name = "Rooms", .columns = columns, .column_count = 1, .count = open ? 2 : 1, .outline = outline, .sort = VP_NONE, .current = VP_NONE};
            vp_table(ui, "rooms", &t);
            for (size_t i = t.first; i < t.end; ++i) {
                vp_table_row(&t, i, i, 0);
                vp_cell_text(&t, 0, i ? "Kitchen" : "Ground floor");
                vp_table_row_end(&t);
            }
            VpTableDone done;
            vp_table_done(&t, &done);
            if (done.branch != VP_NONE) open = done.branch_open;
        }
        VpFrame frame;
        CHECK(!vp_ui_frame(ui, &frame));
        CHECK(open == (step == 2) && !find(&frame, "Kitchen") == (step != 2));
    }
    vp_ui_free(ui);
    return 0;
}

static int check_looks(const VpTextTable *table) {
    VpUi *ui = vp_ui_new(VP_ABI_VERSION, table);
    CHECK(ui);
    uint32_t card = 0, last = 0, secret = 0, small = 0, large = 0, area = 0;
    VpEvent hover = {.kind = BYTES("move"), .x = 60, .y = 60};
    for (int pass = 0; pass < 2; ++pass) {
        CHECK(!vp_begin(ui, pass ? &hover : NULL, 400, 300, 1, 0));
        while (vp_next(ui) > 0) {
            vp_open(ui, NULL, &(VpNode){.kind = VP_COLUMN, .padding_x = 40, .padding_y = 40, .gap = 24, .background = "#ffffff"});
            card = vp_open(ui, "card", &(VpNode){.kind = VP_ROW, .flags = VP_WRAP_ROW, .width = 200, .gap = 6, .padding_x = 10, .padding_y = 10,
                .background = "#ffffff", .radius = 8, .cursor = VP_CURSOR_MOVE,
                .shadow = "#000000", .shadow_y = 6, .shadow_blur = 16});
            for (int i = 0; i < 5; ++i)
                last = vp_add(ui, names[i], &(VpNode){.kind = VP_TEXT, .label = names[i], .width = 50, .weight = 400 + 75 * (uint32_t)i, .flags = i & 1 ? VP_ITALIC : 0});
            vp_close(ui);
            vp_open(ui, NULL, &(VpNode){.kind = VP_ROW, .flags = VP_BASELINE, .gap = 8});
            large = vp_add(ui, "large", &(VpNode){.kind = VP_TEXT, .label = "Total", .size = 28});
            small = vp_add(ui, "small", &(VpNode){.kind = VP_TEXT, .label = "in metres", .size = 13});
            secret = vp_add(ui, "secret", &(VpNode){.kind = VP_FIELD, .label = "Password", .value = "hunter2", .flags = VP_SECRET, .max_length = 12, .width = 120});
            vp_close(ui);
            area = vp_open(ui, "area", &(VpNode){.kind = VP_SCROLL, .height = 60, .width = 200, .content_height = 6000, .content_y = 3000,
                .border = "#8499b4", .border_width = {2, 0, 2, 0}});
            vp_add(ui, NULL, &(VpNode){.kind = VP_TEXT, .label = "Row 100"});
            vp_close(ui);
            vp_close(ui);
        }
        VpFrame frame;
        CHECK(!vp_ui_frame(ui, &frame));
        if (!pass) continue;
        VpRect a, b;
        CHECK(!vp_ui_bounds(ui, card, &a) && !vp_ui_bounds(ui, last, &b));
        CHECK(b.y > a.y + 20 && b.y + b.height <= a.y + a.height);
        CHECK(!vp_ui_bounds(ui, large, &a) && !vp_ui_bounds(ui, small, &b));
        CHECK(b.y > a.y && b.y + b.height < a.y + a.height);
        char *state = (char *)calloc(frame.state.len + 1, 1);
        CHECK(state);
        memcpy(state, frame.state.ptr, frame.state.len);
        CHECK(strstr(state, "\"cursor\":\"move\"") && strstr(state, "\"secret\":true"));
        free(state);
        VpDevice *device = vp_device_new(400, 300, VP_AUTO);
        uint8_t *pixels = (uint8_t *)malloc(400 * 300 * 4);
        CHECK(device && pixels && secret && area);
        CHECK(!vp_device_render(device, &frame.scene) && !vp_device_read(device, pixels, 400 * 300 * 4));
        const char *path = getenv("VIEWPORT_CHECK_IMAGE");
        FILE *out = path ? fopen(path, "wb") : NULL;
        if (out) {
            fprintf(out, "P6 400 300 255\n");
            for (size_t i = 0; i < 400 * 300; ++i) fwrite(pixels + i * 4, 1, 3, out);
            fclose(out);
        }
        CHECK(!vp_ui_bounds(ui, card, &a));
#define DARK(px, py) (255 - pixels[((int)(py) * 400 + (int)(px)) * 4])
        float middle = a.x + 100, below = a.y + a.height;
        CHECK(DARK(middle, below + 2) > DARK(middle, below + 10) && DARK(middle, below + 10) > DARK(middle, below + 18));
        CHECK(DARK(middle, below + 18) > 0 && !DARK(middle, below + 23) && !DARK(middle, a.y + 4));
        CHECK(!vp_ui_bounds(ui, area, &a));
        /* The bar's thumb, halfway down. */
        CHECK(DARK(a.x + a.width - 5, a.y + 30) > 40 && !DARK(a.x + a.width - 5, a.y + 6));
#undef DARK
        free(pixels);
        vp_device_free(device);
    }
    vp_ui_free(ui);
    return 0;
}


/* An app's own layers, in time, down to pixels. */
static int check_keys(const VpTextTable *table) {
    VpUi *ui = vp_ui_new(VP_ABI_VERSION, table);
    CHECK(ui);
    CHECK(vp_set_keys(ui, "ctrl+x ctrl+s file.save\nhyper+q quit") == 2);
    CHECK(!vp_set_keys(ui, "ctrl+x ctrl+s file.save\nctrl+n -"));
    struct { const char *key; uint32_t command_key; int saved, made; } steps[] = {
        {"x", 0, 0, 0}, {"s", 0, 1, 0}, {"s", 0, 2, 0}, {"n", 0, 2, 0}, {"s", 1, 2, 0},
    };
    int saved = 0, made = 0;
    CHECK(!vp_begin(ui, NULL, 400, 300, 1, 0));
    while (vp_next(ui) > 0) { }
    for (size_t i = 0; i < COUNT(steps); ++i) {
        VpEvent event = {.kind = BYTES("key"), .text = {(const uint8_t *)steps[i].key, 1}, .modifiers = 2, .command_key = steps[i].command_key};
        CHECK(!vp_begin(ui, &event, 400, 300, 1, 0));
        while (vp_next(ui) > 0) {
            if (vp_command(ui, "file.save", "mod+s")) ++saved;
            if (vp_command(ui, "file.new", "mod+n")) ++made;
        }
        CHECK(saved == steps[i].saved && made == steps[i].made);
    }
    vp_ui_free(ui);
    return 0;
}

/* Asks for a file, and gets it from this function in place of a window. */
static int check_files(const VpTextTable *table) {
    VpUi *ui = vp_ui_new(VP_ABI_VERSION, table);
    CHECK(ui);
    static const VpFileKind kinds[] = {{"Pictures", "png,jpg"}};
    const VpFileOptions options = {.kinds = kinds, .kind_count = 1, .name = "a.png"};
    static const uint8_t data[] = {1, 0, 2};
    VpEvent steps[] = {
        {.kind = BYTES("layout")}, {.kind = BYTES("layout")},
        {.kind = BYTES("file"), .target = 1, .text = BYTES("/tmp/a.png"), .data = {data, sizeof data}},
        {.kind = BYTES("close")},
        {.kind = BYTES("file"), .target = 2, .a = 2, .text = BYTES("disk full")},
    };
    int opened = 0, failed = 0, asked = 0;
    for (size_t i = 0; i < COUNT(steps); ++i) {
        int first = 1;
        CHECK(!vp_begin(ui, &steps[i], 300, 200, 1, 0));
        while (vp_next(ui) > 0) {
            VpFile file;
            if (i == 1 && first) {
                vp_open_file(ui, "open", &options);
                vp_save_file(ui, "save", data, sizeof data, &options);
            }
            first = 0;
            if (vp_file_answer(ui, "open", &file) == VP_FILE)
                opened += !strcmp(file.name, "a.png") && !strcmp(file.place, "/tmp/a.png") && file.data.len == 3 && file.data.ptr[2] == 2 && file.last;
            if (vp_file_answer(ui, "save", &file) == VP_FAILED) failed += !strcmp(file.problem, "disk full");
            vp_unsaved(ui);
            asked += vp_close_asked(ui);
        }
        VpFrame frame;
        CHECK(!vp_ui_frame(ui, &frame));
        CHECK(frame.data.len == (i == 1 ? sizeof data : 0));
    }
    CHECK(opened == 1 && failed == 1 && asked == 1);
    vp_ui_free(ui);
    return 0;
}

/* The app's own style, colors and corners, and back. */
static int check_style(const VpTextTable *table) {
    VpUi *ui = vp_ui_new(VP_ABI_VERSION, table);
    VpDevice *device = vp_device_new(200, 100, VP_AUTO);
    uint8_t *pixels = (uint8_t *)malloc(200 * 100 * 4);
    CHECK(ui && device && pixels);
    CHECK(vp_look(ui, 9999, &(VpNode){0}) < 0 && vp_theme_color(ui, "surfaces", "#ffffff", NULL) < 0 && vp_theme_color(ui, "surface", "blueish", NULL) < 0);
    for (int i = 0; i < 3; ++i) {
        if (i == 1) {
            CHECK(!vp_style(ui, &(VpMeasures){.height = 50, .corner = 10}));
            CHECK(!vp_look(ui, VP_PART_BUTTON, &(VpNode){.background = "#00ff00", .border = "#00ff00", .corners = VP_CORNERS(VP_CUT, VP_SQUARE, VP_ROUND, VP_ROUND)}));
            CHECK(!vp_theme_color(ui, "surface", "#0000ff", NULL));
        } else if (i == 2) {
            CHECK(!vp_style(ui, NULL) && !vp_theme_color(ui, "surface", NULL, NULL));
        }
        uint32_t button = 0;
        CHECK(!vp_begin(ui, NULL, 200, 100, 1, 0));
        while (vp_next(ui) > 0) {
            CHECK(vp_look(ui, VP_PART_BUTTON, &(VpNode){0}) < 0);
            button = vp_add(ui, "go", &(VpNode){.kind = VP_BUTTON, .label = "Go", .width = 100});
        }
        VpFrame frame;
        VpRect box;
        CHECK(!vp_ui_frame(ui, &frame) && !vp_ui_bounds(ui, button, &box));
        CHECK(!vp_device_render(device, &frame.scene) && !vp_device_read(device, pixels, 200 * 100 * 4));
        CHECK(box.height == (i == 1 ? 50 : 32));
#define GREEN(left, down) (pixels[(200 * (size_t)(box.y + (down)) + (size_t)(box.x + (left))) * 4 + 1] == 255 && pixels[(200 * (size_t)(box.y + (down)) + (size_t)(box.x + (left))) * 4] == 0)
        /* A cut corner has less than a round one, and a square one all of it. */
        if (i == 1) CHECK(!GREEN(3, 4) && GREEN(6, 6) && GREEN(99, 0) && !GREEN(0, 49) && GREEN(4, 45));
        const uint8_t *page = pixels + (200 * 99 + 199) * 4;
        CHECK((page[2] == 255 && page[0] == 0) == (i == 1));
    }
    free(pixels);
    vp_device_free(device);
    vp_ui_free(ui);
    return 0;
}

static int check_layers(const VpTextTable *table) {
    VpUi *ui = vp_ui_new(VP_ABI_VERSION, table);
    VpDevice *device = vp_device_new(400, 300, VP_AUTO);
    uint8_t *pixels = (uint8_t *)malloc(400 * 300 * 4);
    CHECK(ui && device && pixels);
    int open = 0, builds = 0;
    size_t material = 1;
    static const char *const materials[] = {"Wood", "Brick", "Stone"};
    uint32_t button = 0, card = 0;
    VpRect box = {0};
    struct { VpEvent event; int open, builds; int red; } steps[] = {
        /* red: 0 no, 1 partly, 2 fully, at the middle of the card. */
        {{.kind = BYTES("layout"), .time = 1000}, 0, 1, 0},
        {{.kind = BYTES("action"), .text = BYTES("open"), .time = 1000}, 1, 2, 0},
        {{.kind = BYTES("frame"), .time = 1050}, 1, 0, 1},
        {{.kind = BYTES("frame"), .time = 1200}, 1, 0, 2},
        {{.kind = BYTES("key"), .text = BYTES("Escape"), .time = 1300}, 0, 2, 2},
        {{.kind = BYTES("frame"), .time = 1350}, 0, 0, 1},
        {{.kind = BYTES("frame"), .time = 1500}, 0, 0, 0},
    };
    for (size_t i = 0; i < COUNT(steps); ++i) {
        builds = 0;
        CHECK(!vp_begin(ui, &steps[i].event, 400, 300, 1, 0));
        while (vp_next(ui) > 0) {
            ++builds;
            button = vp_add(ui, "open", &(VpNode){.kind = VP_BUTTON, .label = "Open", .action = "open", .width = 90});
            if (vp_clicked(ui, button)) open = 1;
            material = vp_select(ui, "material", "Material", materials, 3, material);
            if (!open) continue;
            card = vp_open(ui, "card", &(VpNode){.kind = VP_COLUMN, .label = "Card", .width = 120, .height = 60, .background = "#ff0000",
                .layer = VP_LAYER_FLOATING, .place = &(VpPlace){.side = VP_RIGHT, .anchor = button, .gap = 4},
                .motion = &(VpMotion){.enter = {.fade = 1}, .exit = {.fade = 1}, .duration = 100}});
            vp_close(ui);
            if (vp_dismissed(ui, card)) open = 0;
        }
        VpFrame frame;
        CHECK(!vp_ui_frame(ui, &frame));
        CHECK(open == steps[i].open && builds == steps[i].builds);
        CHECK(!vp_device_render(device, &frame.scene) && !vp_device_read(device, pixels, 400 * 300 * 4));
        CHECK(!vp_ui_bounds(ui, button, &box));
        const uint8_t *p = pixels + (400 * (size_t)(box.y + 30) + (size_t)(box.x + box.width + 64)) * 4;
        int red = p[0] == 255 && p[1] == 0 ? 2 : p[0] > p[1] + 20 ? 1 : 0;
        CHECK(red == steps[i].red);
        /* It asks for frames only while something moves. */
        int still = red == 0 && i != 1;
        still |= i == 3;
        CHECK((find(&frame, "\"wake\":null") != NULL) == still);
        if (open) {
            CHECK(!vp_ui_bounds(ui, card, &box) && box.width == 120 && box.height == 60);
            CHECK(find(&frame, "\"raised\":true"));
        }
    }
    CHECK(material == 1);
    /* A red tile glides to its new place, and a blue one grows from it. */
    for (int i = 0; i < 4; ++i) {
        VpEvent at = {.kind = BYTES("layout"), .time = 2000 + (i == 2 ? 50 : i == 3 ? 200 : 0)};
        CHECK(!vp_begin(ui, &at, 400, 300, 1, 0));
        while (vp_next(ui) > 0) {
            if (!i) vp_add(ui, "first", &(VpNode){.kind = VP_COLUMN, .height = 100});
            button = vp_add(ui, "tile", &(VpNode){.kind = VP_COLUMN, .width = 40, .height = 100, .background = "#ff0000",
                .motion = &(VpMotion){.duration = 100, .easing = VP_LINEAR, .glide = 1}});
            if (i) card = vp_add(ui, "grows", &(VpNode){.kind = VP_COLUMN, .width = 100, .height = 100, .background = "#0000ff", .layer = 1,
                .place = &(VpPlace){.side = VP_RIGHT, .anchor = button, .gap = 100},
                .motion = &(VpMotion){.duration = 100, .easing = VP_LINEAR, .enter = {.scale = -1}, .source = button}});
        }
        VpFrame frame;
        CHECK(!vp_ui_frame(ui, &frame));
        CHECK(!vp_device_render(device, &frame.scene) && !vp_device_read(device, pixels, 400 * 300 * 4));
        CHECK(!vp_ui_bounds(ui, button, &box));
        const float top[] = {box.y, box.y + 100, box.y + 50, box.y};
        const uint8_t *above = pixels + ((size_t)(top[i] - 5 < 0 ? 0 : top[i] - 5) * 400 + (size_t)box.x + 20) * 4;
        const uint8_t *below = pixels + ((size_t)(top[i] + 5) * 400 + (size_t)box.x + 20) * 4;
        CHECK(below[0] == 255 && below[1] == 0 && (top[i] < 6 || above[1] > 0));
        if (!i) continue;
        /* Half way, the distance from the middle of the red one is half too. */
        CHECK(!vp_ui_bounds(ui, card, &box));
        size_t left = 0;
        const uint8_t *line = pixels + (size_t)(box.y + 50) * 400 * 4;
        while (left < 400 && !(line[left * 4] == 0 && line[left * 4 + 2] == 255)) ++left;
        float middle = box.x - 120, want = i == 1 ? 400 : middle + 120 * (i == 2 ? 0.5f : 1);
        CHECK((float)left - want <= 1 && want - (float)left <= 1);
    }
    /* A ring, a box on top of it, a curve, and a large triangle, by the GPU. */
    static const float triangle[] = {0, 0, 200, 0, 0, 200};
    static const uint8_t lines[] = {VP_LINE, VP_LINE, VP_CLOSE};
    static const float wave[] = {0, 10, 20, 0, 40, 20, 60, 10};
    uint32_t ring = 0, solid = 0, curve = 0;
    CHECK(!vp_begin(ui, &(VpEvent){.kind = BYTES("layout")}, 400, 300, 1, 0));
    while (vp_next(ui) > 0) {
        ring = vp_open(ui, "ring", &(VpNode){.kind = VP_COLUMN, .width = 60, .height = 60, .padding_x = 25, .padding_y = 0, .background = "#ff0000",
            .shape = vp_shape_svg(ui, "M12 1a11 11 0 010 22 11 11 0 010-22zm0 5a6 6 0 000 12 6 6 0 000-12z", 24, 24)});
        vp_add(ui, "bar", &(VpNode){.kind = VP_COLUMN, .height = 8, .background = "#0000ff"});
        vp_close(ui);
        solid = vp_add(ui, "triangle", &(VpNode){.kind = VP_COLUMN, .width = 200, .height = 150, .background = "#00ff00",
            .shape = &(VpShape){.points = triangle, .steps = lines, .point_count = 3, .step_count = 3}});
        curve = vp_add(ui, "wave", &(VpNode){.kind = VP_COLUMN, .width = 60, .height = 20, .border = "#ff00ff", .border_width = {3, 3, 3, 3},
            .shape = vp_shape_smooth(ui, wave, 4, 0)});
        CHECK(!vp_shape_svg(ui, "M0 0 L", 24, 24));
    }
    {
        VpFrame frame;
        CHECK(!vp_ui_frame(ui, &frame));
        CHECK(!vp_device_render(device, &frame.scene) && !vp_device_read(device, pixels, 400 * 300 * 4));
#define AT(dx, dy) (pixels + ((size_t)(box.y + (dy)) * 400 + (size_t)(box.x + (dx))) * 4)
#define IS(p, r, g, b) ((p)[0] == (r) && (p)[1] == (g) && (p)[2] == (b))
        CHECK(!vp_ui_bounds(ui, ring, &box));
        /* The ring, its hole, outside, and the box inside it that is over it. */
        CHECK(IS(AT(8, 30), 255, 0, 0) && !IS(AT(30, 30), 255, 0, 0) && !IS(AT(1, 1), 255, 0, 0) && IS(AT(30, 5), 0, 0, 255));
        CHECK(!vp_ui_bounds(ui, solid, &box));
        CHECK(IS(AT(1, 1), 0, 255, 0) && IS(AT(90, 100), 0, 255, 0) && !IS(AT(110, 100), 0, 255, 0) && IS(AT(40, 40), 0, 255, 0));
        /* Drawn in tiles, but no gaps show. */
        for (int i = 0; i < 100; ++i) CHECK(IS(AT(i, 80), 0, 255, 0) && IS(AT(50, i), 0, 255, 0));
        CHECK(!vp_ui_bounds(ui, curve, &box));
        CHECK(IS(AT(20, 0), 255, 0, 255) && !IS(AT(20, 10), 255, 0, 255));
    }
    /* Pictures: red over blue, 40 by 80, with a clear left half. */
    static uint8_t two[40 * 80 * 4];
    for (size_t i = 0; i < 40 * 80; ++i) {
        two[i * 4] = i < 40 * 40 ? 255 : 0;
        two[i * 4 + 1] = 0;
        two[i * 4 + 2] = i < 40 * 40 ? 0 : 255;
        two[i * 4 + 3] = i % 40 < 20 ? 0 : 255;
    }
    CHECK(vp_picture(ui, 0, 40, 80, two) && !vp_picture(ui, 5, 40, 80, two));
    for (int turn = 0; turn < 2; ++turn) {
        uint32_t whole = 0, cover = 0, faded = 0, small = 0, gone = 0;
        CHECK(!vp_begin(ui, &(VpEvent){.kind = BYTES("layout")}, 400, 300, 1, 0));
        while (vp_next(ui) > 0) {
            vp_open(ui, "column", &(VpNode){.kind = VP_ROW, .background = "#00ff00", .flags = VP_CENTER});
            whole = vp_add(ui, "whole", &(VpNode){.kind = VP_PICTURE, .label = "Whole", .picture = 5});
            cover = vp_add(ui, "cover", &(VpNode){.kind = VP_PICTURE, .picture = 5, .width = 60, .height = 60, .fit = VP_COVER, .radius = 20});
            faded = vp_add(ui, "faded", &(VpNode){.kind = VP_PICTURE, .picture = 5, .height = 80, .motion = &(VpMotion){.pose = {.fade = .5f}}});
            small = vp_add(ui, "small", &(VpNode){.kind = VP_PICTURE, .picture = 5, .width = 5});
            gone = vp_add(ui, "gone", &(VpNode){.kind = VP_PICTURE, .picture = 6, .width = 20, .height = 20});
            vp_close(ui);
        }
        VpFrame frame;
        CHECK(!vp_ui_frame(ui, &frame));
        CHECK(!vp_device_render(device, &frame.scene) && !vp_device_read(device, pixels, 400 * 300 * 4));
        CHECK(!vp_ui_bounds(ui, whole, &box) && box.width == 40 && box.height == 80);
        if (turn) {
            /* Replaced under the same number. */
            CHECK(IS(AT(5, 40), 90, 90, 90) && frame.scene.picture_count == 1);
            break;
        }
        CHECK(IS(AT(5, 5), 0, 255, 0) && IS(AT(30, 5), 255, 0, 0) && IS(AT(30, 75), 0, 0, 255));
        CHECK(!vp_ui_bounds(ui, cover, &box));
        CHECK(IS(AT(45, 25), 255, 0, 0) && IS(AT(45, 35), 0, 0, 255) && IS(AT(59, 0), 0, 255, 0) && IS(AT(10, 30), 0, 255, 0));
        CHECK(!vp_ui_bounds(ui, faded, &box) && box.width == 40);
        CHECK(abs(AT(30, 5)[0] - 128) < 3 && abs(AT(30, 5)[1] - 128) < 3);
        /* Shown small, the edge of the clear half is a mix, but not a dark one. */
        CHECK(!vp_ui_bounds(ui, small, &box) && box.height == 10);
        CHECK(AT(2, 2)[0] + AT(2, 2)[1] > 240 && IS(AT(4, 2), 255, 0, 0));
        CHECK(gone);
        static uint8_t flat[40 * 80 * 4];
        for (size_t i = 0; i < sizeof flat; ++i) flat[i] = i % 4 == 3 ? 255 : 90;
        CHECK(!vp_picture(ui, 5, 40, 80, flat));
    }
    CHECK(!vp_picture(ui, 5, 0, 0, NULL));
    /* Effects: one gives each half a color, one marks the edge, and one that
     * is not allowed leaves the plain color. */
    CHECK(!vp_effect(ui, 1, "fn effect(p: Pixel) -> vec4f { return vec4f(step(p.size.x * 0.5, p.at.x), p.values[7], 0.0, 1.0); }"));
    CHECK(!vp_effect(ui, 2, "fn effect(p: Pixel) -> vec4f { return select(vec4f(1.0), vec4f(0.0, 0.0, 1.0, 1.0), p.edge < 5.0); }"));
    CHECK(!vp_effect(ui, 3, "fn effect(p: Pixel) -> vec4f { loop { } return vec4f(1.0); }"));
    fputs("One effect is refused on purpose:\n", stderr);
    uint32_t halves = 0, edge = 0, plain = 0;
    CHECK(!vp_begin(ui, &(VpEvent){.kind = BYTES("layout")}, 200, 150, 2, 0));
    while (vp_next(ui) > 0) {
        vp_open(ui, "column", &(VpNode){.kind = VP_ROW, .background = "#00ff00", .flags = VP_CENTER});
        halves = vp_add(ui, "halves", &(VpNode){.kind = VP_COLUMN, .width = 40, .height = 40, .effect = &(VpEffect){.id = 1, .values = {[7] = 1}}});
        edge = vp_add(ui, "edge", &(VpNode){.kind = VP_COLUMN, .width = 40, .height = 40, .background = "#ff0000", .effect = &(VpEffect){.id = 2}});
        plain = vp_add(ui, "plain", &(VpNode){.kind = VP_COLUMN, .width = 40, .height = 40, .background = "#ff0000", .effect = &(VpEffect){.id = 3}});
        vp_close(ui);
    }
    VpFrame painted;
    CHECK(!vp_ui_frame(ui, &painted) && painted.scene.paint_count == 3 && painted.scene.effect_count == 3);
    /* The second time, whatever was not ready is. */
    for (int i = 0; i < 2; ++i) CHECK(!vp_device_render(device, &painted.scene));
    CHECK(!vp_device_read(device, pixels, 400 * 300 * 4));
#define AT2(X, Y) (pixels + 4 * ((size_t)(2 * (box.y + (Y))) * 400 + (size_t)(2 * (box.x + (X)))))
    CHECK(!vp_ui_bounds(ui, halves, &box) && IS(AT2(10, 20), 0, 255, 0) && IS(AT2(30, 20), 255, 255, 0));
    CHECK(!vp_ui_bounds(ui, edge, &box) && IS(AT2(4, 20), 0, 0, 255) && IS(AT2(6, 20), 255, 255, 255) && IS(AT2(20, 36), 0, 0, 255));
    CHECK(!vp_ui_bounds(ui, plain, &box) && IS(AT2(20, 20), 255, 0, 0));
    for (uint32_t i = 1; i < 4; ++i) CHECK(!vp_effect(ui, i, NULL));
    /* A note in the corner of the window, over a modal box. */
    CHECK(!vp_begin(ui, &(VpEvent){.kind = BYTES("layout")}, 400, 300, 1, 0));
    uint32_t note = 0, box_id = 0;
    while (vp_next(ui) > 0) {
        note = vp_add(ui, "note", &(VpNode){.kind = VP_BUTTON, .label = "Undo", .width = 80, .layer = VP_LAYER_NOTICE,
            .place = &(VpPlace){.side = VP_OVER, .align = VP_END, .align_y = VP_END, .gap = 10, .anchor = VP_THE_WINDOW}});
        button = vp_add(ui, "open", &(VpNode){.kind = VP_BUTTON, .label = "Open"});
        box_id = vp_add(ui, "box", &(VpNode){.kind = VP_COLUMN, .label = "Box", .height = 50, .flags = VP_MODAL, .layer = VP_LAYER_DIALOG,
            .place = &(VpPlace){.side = VP_OVER, .align = VP_FILL, .align_y = VP_MIDDLE, .gap = 20, .anchor = VP_THE_WINDOW}});
    }
    VpFrame last;
    CHECK(!vp_ui_frame(ui, &last));
    CHECK(!vp_ui_bounds(ui, note, &box) && box.x == 310 && box.y == 258);
    CHECK(!vp_ui_bounds(ui, box_id, &box) && box.x == 20 && box.y == 125 && box.width == 360 && box.height == 50);
    free(pixels);
    vp_device_free(device);
    vp_ui_free(ui);
    return 0;
}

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
        {.kind = BYTES("focus"), .target = app->field},
        {.kind = BYTES("key"), .text = BYTES("a"), .modifiers = VP_CTRL},
        {.kind = BYTES("paste"), .text = BYTES("Summer totals")},
        {.kind = BYTES("click"), .target = app->add},
    };
    for (size_t i = 0; i < COUNT(events); ++i) CHECK(update(app, &view, &events[i], &frame) == 1);
    CHECK(!strcmp(app->title, "Summer totals") && app->bars == 4);
    /* Switching windows keeps the field. Leaving it keeps its history. */
    VpEvent away[] = {
        {.kind = BYTES("focus"), .target = app->field},
        {.kind = BYTES("inactive")},
        {.kind = BYTES("text"), .text = BYTES("!")},
        {.kind = BYTES("blur")},
        {.kind = BYTES("focus"), .target = app->field},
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
    CHECK(!vp_ui_bounds(app->ui, vp_object_id(app->ui, app->chart, 1), &bar));
    VpEvent click_bar = {.kind = BYTES("click"), .x = bar.x + 2, .y = bar.y + 2};
    CHECK(update(app, &view, &click_bar, &frame) == 1 && app->selected == 2);
    VpEvent adjust = {.kind = BYTES("adjust"), .target = app->slider, .x = 12};
    CHECK(update(app, &view, &adjust, &frame) == 1 && app->bars == 12);
    CHECK(update(app, &view, &events[3], &frame) == 0 && app->bars == 12);
    VpEvent named = {.kind = BYTES("action"), .text = BYTES("bars.reset")};
    CHECK(update(app, &view, &named, &frame) == 1 && app->bars == 3);
    VpRect area = {20, 70, 180, 100};
    VpNode menu[] = {
        {.id = 70010, .kind = VP_LISTBOX, .label = "Series"},
        {.id = 70011, .parent = 70010, .kind = VP_OPTION, .label = "Summer"},
    };
    CHECK(!vp_ui_overlay(app->ui, menu, COUNT(menu), area, 1));
    CHECK(!vp_ui_frame(app->ui, &frame));
    CHECK(frame.scene.layer_count >= 2);
    VpEvent reset = {.kind = BYTES("click"), .target = app->reset};
    app->bars = 5;
    CHECK(!update(app, &view, &reset, &frame) && app->bars == 5);
    CHECK(!vp_device_resize(device, 320, 200));
    CHECK(vp_device_resize(device, 0, 0) < 0);
    vp_device_free(device);
    puts("PASS  C components, layers, animation, layout, text, input, modal layer, GPU draw and RGBA readback");
    return 0;
}

int main(int argc, char **argv) {
    if (vp_runtime_version() != VP_ABI_VERSION) {
        fprintf(stderr, "viewport.h is version %u, the runtime is %u\n", VP_ABI_VERSION, vp_runtime_version());
        return 1;
    }
    VpTextTable table;
    VpText *text = vp_text_new(&table);
    if (!text) return 1;
    VpClient client = {0};
    if (vp_web_open(&table, &client)) { vp_text_free(text); return 1; }
    Panel *app = (Panel *)client.user;
    int status;
    if (argc == 2 && !strcmp(argv[1], "--check")) {
        status = check_library(&table);
        if (!status) status = check_looks(&table) || check_form(&table) || check_table(&table) || check_outline(&table);
        if (!status) status = check_keys(&table) || check_files(&table) || check_style(&table) || check_layers(&table);
        if (!status) status = check_panel(app);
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
