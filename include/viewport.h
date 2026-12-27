#ifndef VIEWPORT_H
#define VIEWPORT_H

/* C11 / C++17 embedding API, version 1. The only required library is
 * libviewport_ui. The optional runtime supplies fonts, GPU and windows.
 * All strings are UTF-8. Pass a zero-initialized struct, then set fields.
 * Each instance has one owner and may not be used concurrently. */

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

#define VP_ABI_VERSION 9u

typedef struct VpUi VpUi;
typedef struct VpText VpText;
typedef struct VpBytes { const uint8_t *ptr; size_t len; } VpBytes;
typedef struct VpRect { float x, y, width, height; } VpRect;

typedef struct VpGlyph {
    uint32_t id, cluster;
    float x_offset, y_offset, advance;
} VpGlyph;
typedef struct VpWeightRun { size_t end; uint32_t look; } VpWeightRun;
typedef struct VpLine { size_t start, end; float width; } VpLine;
typedef struct VpSpan { size_t start, end; float leading, trailing; size_t word; } VpSpan;
typedef struct VpMetrics { float width, line_height, baseline; } VpMetrics;
typedef struct VpBitmap {
    const uint8_t *pixels;
    uint32_t width, height;
    int32_t left, top;
} VpBitmap;

/* A custom engine may implement this table. The numbers after size are
 * the look and the family index (or subpixel quarter for draw). A look has
 * the weight, 100 to 900, in its low 16 bits, and bit 16 set for italic.
 * The engine owns the arrays until the next call to the same function. */
typedef struct VpTextTable {
    VpText *context;
    void (*measure)(VpText *, const uint8_t *, size_t, float, uint32_t, uint32_t, VpMetrics *);
    const VpGlyph *(*shape)(VpText *, const uint8_t *, size_t, float, uint32_t, uint32_t, size_t *);
    const VpLine *(*wrap)(VpText *, const uint8_t *, size_t, float, uint32_t, uint32_t, float, size_t *);
    uint32_t (*draw)(VpText *, uint32_t, float, uint32_t, uint32_t, VpBitmap *);
    int32_t (*find)(VpText *, const uint8_t *, size_t);
    const VpSpan *(*spans)(VpText *, const uint8_t *, size_t, float, uint32_t, uint32_t, size_t *);
    /* Optional on custom text stacks. End offsets are UTF-8 bytes. */
    const VpLine *(*wrap_runs)(VpText *, const uint8_t *, size_t, float, uint32_t, const VpWeightRun *, size_t, float, size_t *);
} VpTextTable;

/* The two GPU instance streams and their paint order. Units here are
 * physical pixels. The clip is min x, min y, max x, max y. A box with a
 * negative alpha is part of a shape: `style` is its place in the atlas. With
 * -2 or less it is a picture: red is its number, green the corner radius,
 * alpha -2 minus the opacity, and `style` the part of it that shows. */
typedef struct VpBoxInstance { float rect[4], color[4], clip[4], style[4]; } VpBoxInstance;
typedef struct VpGlyphInstance { float rect[4], uv[4], color[4], clip[4]; } VpGlyphInstance;
typedef struct VpLayer { uint32_t rects, glyphs; } VpLayer;
typedef struct VpPicture {
    const uint8_t *pixels; /* Straight RGBA, 4 * width bytes in a row */
    uint32_t id, width, height, revision;
} VpPicture;
typedef struct VpEffectSource {
    const uint8_t *source;
    size_t len;
    uint32_t id, revision;
} VpEffectSource;
/* The instances that an effect colors, and its input in target pixels. */
typedef struct VpPaint {
    float box[4], light[4], state[4], values[8], opacity[4];
    uint32_t effect, glyphs, first, count;
} VpPaint;
typedef struct VpDrawList {
    const VpBoxInstance *rects;
    size_t rect_count;
    const VpGlyphInstance *glyphs;
    size_t glyph_count;
    const VpLayer *layers;
    size_t layer_count;
    const uint8_t *atlas;
    uint32_t atlas_width, atlas_height, atlas_revision;
    const VpPicture *pictures; /* All that the app has, for a renderer to keep. */
    size_t picture_count;
    const VpEffectSource *effects; /* All that the app has. */
    size_t effect_count;
    const VpPaint *paints; /* For each kind of instance in its order. */
    size_t paint_count;
} VpDrawList;
typedef struct VpFrame {
    VpDrawList scene;
    /* JSON object containing the semantic UI snapshot, cursor and issues.
     * "wake" is how many milliseconds later to send a "frame" event, zero for
     * the next refresh of the screen, or null. An item in ui.nodes leaves out whatever is null or false. Its "hash"
     * changes when anything else in it does. */
    VpBytes state;
    VpBytes data; /* What to write to the files that "requests" in the state asks to save. */
    /* 1: the event changed nothing, and the rest of this is empty. Keep what
     * the last frame had. Only for vp_begin. */
    uint32_t same;
} VpFrame;

enum VpKind {
    VP_COLUMN, VP_ROW, VP_SCROLL, VP_TEXT, VP_HEADING, VP_BUTTON,
    VP_FIELD, VP_CHECKBOX, VP_COMBOBOX, VP_OPTION, VP_SURFACE,
    VP_LISTBOX, VP_DIALOG, VP_STATUS, VP_SEPARATOR, VP_SLIDER, VP_SPLITTER,
    VP_PICTURE /* See vp_picture. */
};
enum VpFit { VP_CONTAIN, VP_COVER, VP_STRETCH };
enum VpFlags {
    VP_DISABLED = 1u << 0,  VP_SELECTED = 1u << 1,
    VP_CHECKED = 1u << 2,   VP_PRIMARY = 1u << 3,
    VP_MULTILINE = 1u << 4, VP_READ_ONLY = 1u << 5,
    VP_INVALID = 1u << 6,   VP_EXPANDED = 1u << 7,
    VP_BOLD = 1u << 8,      VP_CENTER = 1u << 9,
    VP_TOGGLE = 1u << 10,     VP_STACKED = 1u << 11,
    VP_KEEP_FOCUS = 1u << 12, /* pointer presses preserve keyboard focus */
    VP_ACTIVATABLE = 1u << 13, VP_FOCUSABLE = 1u << 14,
    VP_SKIP_TAB = 1u << 15, VP_BRANCH = 1u << 16,
    VP_PRECISE_HIT = 1u << 17, VP_ITALIC = 1u << 18,
    VP_WRAP_ROW = 1u << 19, /* VP_ROW: continue on more lines */
    VP_SECRET = 1u << 20,   /* VP_FIELD: a password, shown as dots */
    VP_BASELINE = 1u << 21, /* VP_ROW: align the children's first lines of text */
    VP_MODAL = 1u << 22,    /* With a layer: nothing below it takes input. */
    VP_PASS_THROUGH = 1u << 23, /* The pointer goes through it, as with a tooltip. */
    VP_ALL_KEYS = 1u << 24 /* While it has the focus it gets every key. See vp_keystroke. */
};
/* Collection roles are independent of presentation. A VP_ROW container
 * can be a VP_ROLE_ROW and a VP_TEXT or VP_BUTTON can be its header.
 * Positions, levels and indices are one-based. Counts include virtual
 * rows outside the frame. Use zero for unspecified values and IDs. */
enum VpRole {
    VP_ROLE_AUTO, VP_ROLE_GRID, VP_ROLE_ROWGROUP, VP_ROLE_ROW,
    VP_ROLE_COLUMNHEADER, VP_ROLE_ROWHEADER, VP_ROLE_GRIDCELL,
    VP_ROLE_TREE, VP_ROLE_TREEITEM, VP_ROLE_LIST, VP_ROLE_LISTITEM,
    VP_ROLE_MENU, VP_ROLE_MENUITEM, VP_ROLE_TOOLTIP
};
enum VpSort { VP_UNSORTED, VP_ASCENDING, VP_DESCENDING };
typedef struct VpCollection {
    uint32_t role, rows, columns, row, column, level, position, size, sort;
    uint32_t active, controls; /* IDs of active descendant and controlled group */
} VpCollection;

enum VpAxis { VP_WIDTH, VP_HEIGHT };
enum VpSource { VP_UNITS, VP_NATURAL, VP_FINAL };
enum VpBound { VP_AT_LEAST, VP_AT_MOST, VP_EQUAL };
typedef struct VpRule {
    uint32_t axis, source, bound, other_id;
    /* VP_UNITS uses value. Other sources use the other element's size
     * on the same axis. Zero scale means 1. Offset is added last. */
    float value, scale, offset;
} VpRule;

enum VpInputMode {
    VP_KEYS_TEXT, VP_KEYS_DECIMAL, VP_KEYS_NUMERIC, VP_KEYS_TEL,
    VP_KEYS_SEARCH, VP_KEYS_EMAIL, VP_KEYS_URL
};
enum VpTextOverflow {
    VP_WRAP = 0, VP_CLIP, VP_ELLIPSIS, VP_SHRINK, VP_SCROLL_TEXT
};

/* The pointer's shape, as in CSS. */
enum VpCursor {
    VP_CURSOR_AUTO, VP_CURSOR_DEFAULT, VP_CURSOR_POINTER, VP_CURSOR_TEXT,
    VP_CURSOR_CROSSHAIR, VP_CURSOR_GRAB, VP_CURSOR_GRABBING, VP_CURSOR_MOVE,
    VP_CURSOR_EW_RESIZE, VP_CURSOR_NS_RESIZE, VP_CURSOR_NWSE_RESIZE,
    VP_CURSOR_NESW_RESIZE, VP_CURSOR_NOT_ALLOWED, VP_CURSOR_WAIT, VP_CURSOR_NONE
};

/* Puts an element beside another one or over it, instead of among its siblings,
 * where it takes no space. It still belongs there for keys, state and the Tab
 * order. One with a layer always stays inside the window: it flips to the side
 * with more room, and gets smaller if it must. */
enum VpSide { VP_BELOW, VP_ABOVE, VP_RIGHT, VP_LEFT, VP_OVER };
enum VpAlign { VP_START, VP_MIDDLE, VP_END, VP_FILL /* as large as the anchor */ };
#define VP_THE_WINDOW 0xffffffffu
typedef struct VpPlace {
    uint32_t side;
    uint32_t align;    /* Along that side, or left to right with VP_OVER. */
    uint32_t align_y;  /* Top to bottom, only with VP_OVER. */
    uint32_t anchor;   /* An ID, zero for the element it is in, or VP_THE_WINDOW. */
    float gap;         /* From the anchor, or from its edges inwards. */
    uint32_t at_point; /* Use x, y from the top left of the anchor instead. */
    float x, y;
} VpPlace;

/* The layers of the ready-made controls. Higher numbers go on top. They are
 * your own to choose, from 1 to 255: these leave room between them. */
enum VpLayers {
    VP_LAYER_RAISED = 10,   /* What is being dragged, or stays in view */
    VP_LAYER_FLOATING = 20, /* Menus and lists that open */
    VP_LAYER_DIALOG = 30,
    VP_LAYER_NOTICE = 40,   /* Messages that a dialog should not hide */
    VP_LAYER_HINT = 50      /* Tooltips */
};

/* An outline in place of an element's box: `background` fills it, and `border`
 * runs along it with border_width[0]. What is inside is not clipped. */
enum VpStep {
    VP_MOVE,      /* One point: begin another outline there. */
    VP_LINE,      /* One point. */
    VP_QUADRATIC, /* Two: a curve towards the first that ends in the second. */
    VP_CUBIC,     /* Three: towards the first, and from the second to the third. */
    VP_CLOSE      /* None: back to where the outline began. */
};
typedef struct VpShape {
    const float *points;  /* x and y of each. The first begins an outline. */
    const uint8_t *steps;
    size_t point_count, step_count;
    /* What it was drawn for: it is made to fit the element. Or zero, when the
     * points are in units from the top left of the element. */
    float width, height;
} VpShape;

/* How an element is drawn with everything in it, compared to its place in the
 * layout. All zero changes nothing. */
enum VpCorner { VP_ROUND, VP_CUT, VP_SQUARE };
#define VP_CORNERS(top_left, top_right, bottom_right, bottom_left) \
    ((uint32_t)(top_left) | (uint32_t)(top_right) << 2 | (uint32_t)(bottom_right) << 4 | (uint32_t)(bottom_left) << 6)
typedef struct VpPose {
    float fade; /* 1 is invisible. */
    float x, y;
    float scale; /* Around its center. Zero means 1. */
} VpPose;
/* A spring keeps its speed when it is interrupted half way. */
enum VpEasing { VP_EASE_OUT, VP_EASE_IN_OUT, VP_LINEAR, VP_SPRING };
/* Changes of the pose, background and border color take time, in milliseconds.
 * It starts from the pose enter when it first appears, and leaves in the pose
 * exit when it is gone. Only for elements with a key. */
typedef struct VpMotion {
    VpPose pose, enter, exit;
    float duration, delay; /* Zero duration means 150. */
    uint32_t easing;
    uint32_t glide;  /* Also when the layout puts it somewhere else in its parent. */
    uint32_t source; /* The element it comes from: poses scale around that one. */
} VpMotion;

/* Colors part of an element with a function given to vp_effect. The part's
 * plain color shows until that is ready, and where there are no effects. */
enum VpEffectPart { VP_ON_BACKGROUND, VP_ON_BORDER, VP_ON_TEXT };
typedef struct VpEffect {
    uint32_t id;
    uint32_t part;
    float values[8]; /* What the function makes of them. */
} VpEffect;

/* A parent precedes its children. The first node is the root (parent 0).
 * IDs 1..0x7fffffff are app-owned and must be unique across all layers.
 * Use the same IDs on the next frame to preserve focus and local history.
 * A field keeps its undo history after focus leaves it, while its value is
 * unchanged. So give fields new IDs when they show a different object.
 * Ordinary strings are NUL-terminated and copied by the layout call. */
typedef struct VpNode {
    uint32_t id, parent, kind, flags;
    const char *label, *value, *placeholder, *action, *description;
    /* #rrggbb, #rrggbbaa or "@name". Named ones follow the theme, and the
     * first row also changes on hover, press and focus:
     * @button @button_border @button_text @primary @primary_text @item
     * @item_text @field @field_border @field_text, or
     * @surface @surface_raised @text_primary @text_secondary @accent @border */
    const char *foreground, *background;
    /* Logical units. Zero width, height, size or maximum means automatic. */
    float width, height, flex, gap, padding_x, padding_y, size, radius;
    float min_width, min_height, max_width, max_height, scroll_top;
    const VpRule *rules;
    size_t rule_count;
    uint32_t text_overflow;
    /* Line height is a multiple of the font size. Zero uses the default. */
    float line_height, min_text_size, scroll_left;
    /* VP_SLIDER. Zero range_step defaults to one. The optional string
     * value describes the setting with its units for screen readers.
     * VP_SPLITTER goes between two flex children of a VP_ROW or a
     * VP_COLUMN (set VP_STACKED). Apply range_value, 0..100, and
     * 100-range_value to the leading and trailing flex weights. */
    float range_min, range_max, range_step, range_value;
    uint32_t input_mode; /* VP_FIELD keyboard hint. Never restricts input. */
    const VpCollection *collection;
    const char *border; /* A color. Draws a line one unit wide around it. */
    /* Top, right, bottom, left. All zero means 1 on every side. */
    float border_width[4];
    /* 100 to 900. Zero means normal, or bold with VP_BOLD. */
    uint32_t weight;
    uint32_t max_length; /* VP_FIELD: most characters a person can enter */
    uint32_t cursor;     /* VpCursor. Zero follows what the element does. */
    /* A soft shadow under it. No color means none. */
    const char *shadow;
    float shadow_x, shadow_y, shadow_blur;
    /* VP_SCROLL whose app builds only the part on screen: the full size,
     * and where that part starts. scroll_top and scroll_left count from there. */
    float content_width, content_height, content_x, content_y;
    /* Draws it over everything in lower layers, outside the clips of what it
     * is in. Counts within the layer it is declared in, so what opens from a
     * dialog is over it. Zero is no layer of its own. */
    uint32_t layer;
    const VpPlace *place;
    const VpMotion *motion;
    const VpShape *shape;
    /* VP_PICTURE: the number given to vp_picture, and a VpFit. The label says
     * what it shows. Without one, screen readers skip it. Its natural size
     * is a unit for each pixel, and its proportions hold if one side is set. */
    uint32_t picture, fit;
    /* What the radius does to each corner: VP_CORNERS(VP_CUT, VP_ROUND, ...),
     * from the top left clockwise. Zero rounds all. */
    uint32_t corners;
    const VpEffect *effect;
} VpNode;

enum VpModifiers { VP_SHIFT = 1, VP_CTRL = 2, VP_ALT = 4, VP_META = 8 };
enum VpPointer { VP_MOUSE, VP_TOUCH, VP_PEN };
/* kind is one of layout, down, move, up, click, cancel, focus, blur,
 * key, repeat, release, text, paste, preedit, ime, select, replace, cut,
 * adjust, blink, scroll, menu (a right click, with x and y), button (another button than the first, with x and y: a is
 * 2 for the middle and 3 for the right one, b is 1 if it went down; send menu if nobody handled a right one), gesture,
 * active, inactive (the window is in use, or no longer), frame (time has passed) or action
 * (text is its name; only for vp_begin), close (the user wants to close the window; see vp_unsaved) or
 * file (the answer to a request in the state: target is its ID, a is 0 for a file, 1 if canceled and 2 if it failed,
 * b is 1 if more files follow, text is the place or the problem, and data the contents). Blur ends editing. Inactive
 * means the window lost the keyboard: focus, selection and undo stay. The host reports UTF-8 separately from key names.
 * a/b are anchor/caret in UTF-8 bytes for select/replace, click count
 * and pointer type for pointer events, or preedit caret (UINT32_MAX
 * means end) and unused. For blink, a indicates caret visibility.
 * For move, data may have the points since the last one, each as three floats:
 * x, y and how many milliseconds ago. Send them while the state says "trail".
 * For adjust, x is the new value. For scroll, x/y are deltas. Zero target requests hit testing. */
typedef struct VpEvent {
    VpBytes kind, text;
    float x, y;
    uint32_t target, modifiers, a, b;
    /* gesture uses x/y as the new centroid, dx/dy as its translation
     * and zoom as the ratio of this span to the previous one. */
    float dx, dy, zoom;
    /* In milliseconds, from any starting point. Set it in every event for
     * vp_begin. Zero means unknown: nothing animates then. */
    double time;
    uint32_t less_motion; /* The user's preference: fade, but do not move. */
    uint32_t command_key; /* "mod" in shortcuts is Command, as people expect on a Mac. Else Control. */
    VpBytes data;
} VpEvent;
typedef struct VpResult {
    uint32_t handled, activated, edited, submitted, focus;
    VpBytes action, value;
    /* If adjusted is nonzero it is a slider ID. Apply number in your
     * model, and rebuild the frame to render the accepted value. */
    uint32_t adjusted;
    float number;
} VpResult;

/* Functions returning int32_t return zero on success. A null table uses
 * the built-in bitmap font. Otherwise the text context must outlive ui.
 * Pass the ABI version from this header to vp_ui_new. */
VpUi *vp_ui_new(uint32_t version, const VpTextTable *text);
void vp_ui_free(VpUi *ui);
const char *vp_ui_error(const VpUi *ui);

/* Supply a picture, or replace it, at any time but between vp_ui_frame and the
 * use of that frame. The pixels are copied: straight RGBA, 4 * width * height
 * bytes. id is 1 to 0xffffff, your own choice. Without pixels it is removed. */
int32_t vp_picture(VpUi *ui, uint32_t id, uint32_t width, uint32_t height, const uint8_t *rgba);

/* Supply an effect, or replace it, when vp_picture may be called: a function
 * in WGSL, "fn effect(p: Pixel) -> vec4f", that gives the color of a pixel.
 * specs/app-framework.md says what it can use. It cannot have loops or
 * variables outside functions. One that is refused leaves the plain color, and
 * the window or page reports why. Without a source it is removed. */
int32_t vp_effect(VpUi *ui, uint32_t id, const char *source);

/* The viewport is in logical units. scale = physical / logical pixels.
 * Rebuild from current app data after consuming the preceding event.
 * For separate trees on top call overlay after layout, before frame. */
int32_t vp_ui_layout(VpUi *ui, const VpNode *nodes, size_t count,
                     float width, float height, float scale, uint32_t dark);
int32_t vp_ui_overlay(VpUi *ui, const VpNode *nodes, size_t count, VpRect bounds, uint32_t modal);
int32_t vp_ui_bounds(const VpUi *ui, uint32_t id, VpRect *out);
/* Optional app content in surface-local logical coordinates, clipped to
 * the surface. Rebuild it each frame. A null label draws a filled box. */
int32_t vp_ui_draw(VpUi *ui, uint32_t surface, VpRect rect,
                   const char *color, const char *label, float size_or_radius);
/* Describe one meaningful object after drawing it. Uses id, label,
 * description, action, flags and kind (VP_SURFACE for an image, VP_BUTTON,
 * VP_CHECKBOX, VP_OPTION or VP_HEADING). A surface with objects is a group.
 * VP_PRECISE_HIT keeps pointer events on the surface for app hit testing.
 * Keyboard and assistive activation still use the object's ID. */
int32_t vp_ui_object(VpUi *ui, uint32_t surface, VpRect rect, const VpNode *object);
/* Round caps, same local coordinates and clip as vp_ui_draw. */
int32_t vp_ui_line(VpUi *ui, uint32_t surface, float x0, float y0,
                   float x1, float y1, float width, const char *color);
/* Outputs borrow storage until the next mutating call on this instance.
 * Copy result.value into app data on edit. Call frame after layout and
 * before the first event. Scroll and named app actions are app policy. */
int32_t vp_ui_event(VpUi *ui, const VpEvent *event, VpResult *out);
int32_t vp_ui_frame(VpUi *ui, VpFrame *out);

/* ── Components ───────────────────────────────────────────────────────
 * The recommended way to build an interface. A component is a function that
 * adds elements and asks what happened to them, so everything about a
 * control is in one place. The library makes the IDs.
 *
 *     vp_begin(ui, event, width, height, scale, dark);
 *     while (vp_next(ui) > 0) {
 *         if (vp_button(ui, "add", "Add")) app->count++;
 *     }
 *     vp_ui_frame(ui, &frame); // after drawing on surfaces
 *
 * The loop body runs again if a component used the event, so every element
 * shows the new data. It must do nothing else that should happen only once.
 * For a "frame" event it often does not run at all: the last frame is drawn
 * again, and drawing on surfaces has no effect.
 * Calls made in the loop report no errors: vp_next returns -1 instead.
 * Do not mix this with vp_ui_layout and vp_ui_event on one instance.
 *
 * Keys identify an element between frames. Each is unique within the
 * nearest keyed element around it. Elements that take no input may use
 * NULL. VpNode.id and VpNode.parent are ignored here. */
int32_t vp_begin(VpUi *ui, const VpEvent *event, float width, float height, float scale, uint32_t dark);
int32_t vp_next(VpUi *ui); /* 1: build, 0: the frame is ready, -1: error */
int32_t vp_handled(const VpUi *ui); /* The event was used. */

/* Return the element's ID, for the questions below and VpRule.other_id. */
uint32_t vp_add(VpUi *ui, const char *key, const VpNode *node);
uint32_t vp_open(VpUi *ui, const char *key, const VpNode *node); /* What follows goes inside, until vp_close. */
void vp_close(VpUi *ui);
/* Separate keys for one row of a list, by the row's own ID. Also closed by vp_close. */
void vp_group(VpUi *ui, uint64_t key);

int32_t vp_clicked(VpUi *ui, uint32_t id);
int32_t vp_edited(VpUi *ui, uint32_t id, VpBytes *text); /* Copy the text before vp_next. */
int32_t vp_submitted(VpUi *ui, uint32_t id);
int32_t vp_adjusted(VpUi *ui, uint32_t id, float *value);
/* A key that no control used, while the focus is on or inside this element.
 * The first to ask gets it. */
int32_t vp_pressed(VpUi *ui, uint32_t id, const char *key);
/* Keys such as "mod+shift+z" or "Delete" that nothing used, wherever the focus
 * is, or several in a row, such as "ctrl+x ctrl+s". See command_key for "mod". The first to ask gets them, so ask
 * for those of the whole window last. Not while a dialog is open over it. */
int32_t vp_shortcut(VpUi *ui, const char *keys);
/* The same for a command with a name. The user can give it other keys, and
 * agents can ask for it. keys may be null. */
int32_t vp_command(VpUi *ui, const char *name, const char *keys);
/* The parts of the standard controls. See zig/src/source/style.zig. */
enum VpPart {
    VP_PART_TEXT, VP_PART_HEADING, VP_PART_LABEL, VP_PART_LABEL_DISABLED, VP_PART_HINT,
    VP_PART_PROBLEM, VP_PART_BUTTON, VP_PART_BUTTON_LABEL, VP_PART_BUTTON_ICON, VP_PART_PRIMARY,
    VP_PART_PRIMARY_LABEL, VP_PART_PRIMARY_ICON, VP_PART_FLAT, VP_PART_FLAT_LABEL,
    VP_PART_FLAT_ICON, VP_PART_CHECK, VP_PART_CHECK_LABEL, VP_PART_CHECK_MARK,
    VP_PART_CHECK_MARK_ON, VP_PART_CHECK_TICK, VP_PART_RADIOS, VP_PART_RADIO, VP_PART_RADIO_LABEL,
    VP_PART_RADIO_MARK, VP_PART_RADIO_DOT, VP_PART_TABS, VP_PART_TAB, VP_PART_TAB_LABEL,
    VP_PART_FIELD, VP_PART_NUMBER, VP_PART_SELECT, VP_PART_SELECT_LABEL, VP_PART_SELECT_ICON,
    VP_PART_SLIDER, VP_PART_SLIDER_DONE, VP_PART_SLIDER_HANDLE, VP_PART_SLIDER_REST,
    VP_PART_SPLITTER, VP_PART_SPLITTER_GRIP, VP_PART_COLOR, VP_PART_COLOR_SHOWN, VP_PART_SWATCH,
    VP_PART_MENU, VP_PART_MENU_ITEM, VP_PART_MENU_LABEL, VP_PART_MENU_ICON, VP_PART_MENU_ARROW,
    VP_PART_MENU_KEYS, VP_PART_MENU_GAP, VP_PART_MENU_LINE, VP_PART_DIALOG, VP_PART_DIALOG_COVER,
    VP_PART_PANEL, VP_PART_TOOLTIP, VP_PART_NOTICE, VP_PART_TABLE_HEADER, VP_PART_TABLE_TITLE,
    VP_PART_TABLE_HEADING, VP_PART_TABLE_LINE, VP_PART_TABLE_ARROW, VP_PART_TABLE_BRANCH, VP_PART_TABLE_ROW,
    VP_PART_TABLE_CELL, VP_PART_TABLE_EMPTY,
};
/* The standard look with other measures. Zero keeps one; for none, use a
 * number below zero. */
typedef struct VpMeasures {
    float height, corner, sheet_corner, line, padding, gap;
    float quick, slow; /* How long changes take, in milliseconds. */
} VpMeasures;
/* How the standard controls look. Set it once, or when it should change, and
 * not while building. vp_style begins again from the standard one (measures
 * may be null), and vp_look then changes what is set in the node for one part.
 * The node's ID, texts, kind and what else is not about its look are ignored.
 * Give a color without opacity to hide a border or shadow. */
int32_t vp_style(VpUi *ui, const VpMeasures *measures);
int32_t vp_look(VpUi *ui, uint32_t part, const VpNode *look);
/* The app's own color for a name such as "surface" or "accent" (see VpNode,
 * without the @), by day and by night. Null is the standard one. Those that the
 * user has set always win, and the colors of controls follow from these. */
int32_t vp_theme_color(VpUi *ui, const char *name, const char *light, const char *dark);

/* The user's own keys, before vp_begin. One on each line, with the command
 * last, such as "ctrl+x ctrl+s file.save", or "mod+n -" for nothing. Returns 0,
 * or the number of the line that is wrong, and then changes nothing. */
int32_t vp_set_keys(VpUi *ui, const char *text);
void vp_focus(VpUi *ui, uint32_t id);
/* A key, or text from an input method or a paste, while an element with
 * VP_ALL_KEYS has the focus. Ask vp_shortcut first, as this takes whatever is
 * left. Give the user another way out of the element. */
typedef struct VpKeystroke {
    VpBytes key;  /* Such as "a" or "ArrowUp". Empty for text without a key. */
    VpBytes text; /* What it types, if anything. Until the end of the event. */
    uint32_t plain; /* The key's character without modifiers, or zero. */
    uint32_t modifiers;
    uint32_t released, repeated, pasted;
} VpKeystroke;
int32_t vp_keystroke(VpUi *ui, uint32_t id, VpKeystroke *out);
/* Where text goes in such an element, from the top left of the window. */
void vp_caret(VpUi *ui, VpRect at);
/* Put text on the clipboard, or ask for what is there. That arrives as if the
 * user pasted it. */
void vp_copy(VpUi *ui, const char *text, size_t size);
void vp_paste(VpUi *ui);
/* What an input method is putting together for such an element. */
VpBytes vp_composed(VpUi *ui, uint32_t id);
/* The middle (2) or right (3) button was pressed or released here, or 0. `at`
 * is x and y in the element. */
int32_t vp_other_button(VpUi *ui, uint32_t id, float at[2], int32_t *down);
/* Open an address in the user's browser. Others than https: and http: can
 * start any program, so ask the user before those. */
void vp_open_link(VpUi *ui, const char *address, size_t size);
void vp_notify(VpUi *ui, const char *title, const char *text);
void vp_window_title(VpUi *ui, const char *title);
void vp_fullscreen(VpUi *ui); /* Begins or ends it. */
/* Moving the pointer runs the app only for what the last frame asked here.
 * Otherwise vp_next returns 0 right away and the last frame is drawn again.
 * Colors for VP_LOOK_HOVER and effects need no question.
 *
 * vp_hovered: runs when this changes. */
int32_t vp_hovered(VpUi *ui, uint32_t id);
/* Where the pointer is, from its top left. 0 if it is not over it. Runs for
 * each frame in which it moved there. */
int32_t vp_pointer_in(VpUi *ui, uint32_t id, float at[2]);
/* How far it moved since it was pressed on this. Runs for each such frame. */
int32_t vp_dragged(VpUi *ui, uint32_t id, float by[2]);
/* Every point since the last frame while held down on this, for drawing by
 * hand: how many there are. They last until the next frame is built. At most
 * rate points a second, or all that the device reports if it is zero. */
typedef struct VpPoint { float x, y; double time; } VpPoint;
size_t vp_stroke(VpUi *ui, uint32_t id, float rate, const VpPoint **points);
/* For areas that move or zoom by themselves: how far the wheel turned over it,
 * across and down, or how two fingers moved. x and y are from its top left. */
typedef struct VpPinch { float x, y, dx, dy, zoom; } VpPinch;
int32_t vp_wheel(VpUi *ui, uint32_t id, float by[2]);
int32_t vp_pinched(VpUi *ui, uint32_t id, VpPinch *pinch);
/* The user pressed outside this layer, or Escape: stop building it. Ask after
 * building what is in it, every time. Escape goes to the highest that asks. */
int32_t vp_dismissed(VpUi *ui, uint32_t id);
/* Run again after this many milliseconds, if nothing else happens first. */
void vp_wake(VpUi *ui, double after);
/* A shape from the d of a path in SVG, or a smooth curve through points. They
 * last until the next frame is built. Null if d has a mistake. */
const VpShape *vp_shape_svg(VpUi *ui, const char *d, float width, float height);
const VpShape *vp_shape_smooth(VpUi *ui, const float *xy, size_t point_count, uint32_t closed);
/* What the user just pressed, or what its menu opened from. Zero if nothing.
 * Remember it when you open something, for the source of its VpMotion. */
uint32_t vp_opener(VpUi *ui);
/* A number that moves to target in this many milliseconds, for sizes. For
 * colors, fading and moving, VpMotion does less work. */
float vp_animate(VpUi *ui, const char *key, float target, float duration);
/* Private memory of a component, zero at first and aligned to 16 bytes. It is
 * freed when a frame is built without asking for it. */
void *vp_state(VpUi *ui, const char *key, size_t size);
/* An ID for vp_ui_object, after the loop. vp_clicked accepts it in the loop. */
uint32_t vp_object_id(VpUi *ui, uint32_t surface, uint64_t number);

/* Ready-made components. These return the new value, or the one passed in. */
size_t vp_tabs(VpUi *ui, const char *key, const char *name, const char *const *labels, size_t count, size_t selected);
double vp_number(VpUi *ui, const char *key, const char *name, double value, double min, double max, double step, uint32_t decimals);
/* Returns the new choice, or selected. count means none is selected. */
size_t vp_select(VpUi *ui, const char *key, const char *name, const char *const *labels, size_t count, size_t selected);
#define VP_NONE ((size_t)-1)
typedef struct VpItem {
    const char *label;
    const char *shortcut; /* Keys that choose it, as for vp_shortcut, also while the menu is closed. Or null. */
    const char *action;   /* Its name for agents, or null. */
    uint32_t disabled;
    uint32_t apart;             /* Draw a line above it. */
    const struct VpItem *items; /* A menu of its own, beside this one. The item itself is never chosen. */
    size_t count;
} VpItem;
/* A button that opens a list of commands. Returns the number of the one chosen,
 * or VP_NONE. They count from the top, and what is in an item right after it, so
 * in a menu without others in it these are the places in items. */
size_t vp_menu(VpUi *ui, const char *key, const char *label, const VpItem *items, size_t count);
/* A menu for what an element shows. The user asks for it with the right button,
 * a long press or the menu key: send a "menu" event. Call this after building
 * what is in the element, before vp_close. The shortcuts work while the focus
 * is on it or inside it. Returns the same as vp_menu. */
size_t vp_context_menu(VpUi *ui, uint32_t id, const char *name, const VpItem *items, size_t count);
/* One of a few, all in view. */
size_t vp_radio(VpUi *ui, const char *key, const char *name, const char *const *labels, size_t count, size_t selected, uint32_t disabled);
/* `words` is the value for screen readers, such as "40%", or null. */
double vp_slider(VpUi *ui, const char *key, const char *name, double value, double min, double max, double step, const char *words);
/* A button that opens a panel. Colors are 0xRRGGBBAA. With `alpha`, the user can change how opaque it is. */
uint32_t vp_color(VpUi *ui, const char *key, const char *name, uint32_t rgba, uint32_t alpha, uint32_t disabled);

/* How a number is shown, and read from what the user types. */
typedef struct VpFormat {
    const void *context;
    /* Write UTF-8 into the buffer and return its length. */
    size_t (*write)(const void *context, char *buffer, size_t size, double value);
    /* Return nonzero and set the value, or zero if the text is not one, or not yet. */
    int32_t (*read)(const void *context, const char *text, size_t length, double *value);
    const char *problem; /* What to say then, or null. */
} VpFormat;
/* Inches, as 8' 6 1/2". Also reads 8'6.5, 8 ft 6 in and 102.5. */
extern const VpFormat vp_feet_inches;
typedef struct VpNumber {
    const char *name;        /* In a form row, null takes the label. */
    double value, min, max;  /* No limits if min and max are equal. */
    double step;             /* Zero for no buttons. */
    uint32_t decimals;
    const char *unit;        /* Behind the number, such as "°", or null. */
    const VpFormat *format;  /* In place of decimals and unit, or null. */
    const char *placeholder;
    uint32_t disabled;
} VpNumber;
double vp_number_as(VpUi *ui, const char *key, const VpNumber *number);

/* A part that scrolls when it does not fit, and to what gets the focus in it. */
typedef struct VpArea VpArea;
VpArea *vp_area(VpUi *ui, const char *key);
void vp_area_end(VpArea *area);

/* Forms. The app keeps the data. The form keeps unfinished text, also on pages
 * that are not shown, and knows which problems to show.
 *
 *     VpForm *form = vp_form(ui, "hatch");
 *     vp_form_tabs(form, "Pages", pages, 2);
 *     if (vp_form_page(form, 0)) {
 *         vp_form_row(form, "Spacing", "Between lines", 0);
 *         d->spacing = vp_number_as(ui, "spacing", &(VpNumber){.value = d->spacing, .format = &vp_feet_inches});
 *         if (d->spacing > d->length) vp_form_flaw(form, "Larger than the wall");
 *         vp_form_row_end(form);
 *         vp_form_page_end(form);
 *     }
 *     ...
 *     int answer = vp_form_done(form, "OK", "Cancel");
 *
 * Say what is wrong with a field right after it, each time. The form shows it
 * once the user has left the field or wants to be done. */
enum VpAnswer { VP_UNDECIDED, VP_OK, VP_CANCEL, VP_OTHER };
typedef struct VpForm VpForm; /* Until the end of the form. */
VpForm *vp_form(VpUi *ui, const char *key);
void vp_form_tabs(VpForm *form, const char *name, const char *const *labels, size_t count);
/* Nonzero if this page is to be built now, also when the form only checks it.
 * Then close it with vp_form_page_end. A form without pages needs neither. */
int32_t vp_form_page(VpForm *form, size_t page);
void vp_form_page_end(VpForm *form);
/* A label, and the controls until vp_form_row_end. The hint may be null. */
void vp_form_row(VpForm *form, const char *label, const char *hint, uint32_t disabled);
void vp_form_flaw(VpForm *form, const char *message);
void vp_form_row_end(VpForm *form);
/* Something that is not about one field. Nothing if null or empty. */
void vp_form_notice(VpForm *form, const char *message);
/* The buttons, and the end of the form. VP_OK comes only when no page has a
 * problem. `cancel` may be null. */
int32_t vp_form_done(VpForm *form, const char *ok, const char *cancel);
/* The end of a form with your own buttons. Nonzero once it is all right. */
int32_t vp_form_finish(VpForm *form, uint32_t wanted);
/* A small dialog to be sure of something. Build it until there is an answer.
 * `other` is a third one, such as "Discard" beside "Save", or null. */
int32_t vp_confirm(VpUi *ui, const char *key, const char *title, const char *message, const char *ok, const char *other, const char *cancel);

/* Files. Ask in answer to a click or key, because browsers refuse otherwise,
 * and look for the answer to the same name in every build. The window goes on
 * while the user chooses. Only with a host that knows requests, such as
 * vp_window_run and vp_web_open. Strings are copied. */
typedef struct VpFileKind {
    const char *name;       /* Such as "Pictures". */
    const char *extensions; /* Such as "png,jpg". */
} VpFileKind;
typedef struct VpFileOptions {
    const char *title;
    const VpFileKind *kinds;
    size_t kind_count;
    /* To open: let the user choose several, and do not read them. A browser
     * reads them anyway, because there the app cannot. */
    uint32_t many, unread;
    /* To save: a name to suggest, or the place from an earlier answer. The
     * file there is replaced without a question, unless `ask` is set. */
    const char *name, *place;
    uint32_t ask;
} VpFileOptions;
void vp_open_file(VpUi *ui, const char *name, const VpFileOptions *options);
void vp_save_file(VpUi *ui, const char *name, const void *data, size_t size, const VpFileOptions *options);
enum VpFileAnswer { VP_NO_ANSWER, VP_FILE, VP_CANCELED, VP_FAILED };
/* All of it lasts until the end of the build. */
typedef struct VpFile {
    /* Where to save it again: a path on a desktop. In a browser only this page
     * knows what it means, and it is empty if the page cannot write there. */
    const char *place, *name;
    VpBytes data;
    uint32_t last; /* Zero if more files follow. */
    const char *problem; /* With VP_FAILED. */
} VpFile;
int32_t vp_file_answer(VpUi *ui, const char *name, VpFile *out);
/* Closing the window would lose something. Say so in every build while that is
 * true. It then stays open, and vp_close_asked returns 1 once: ask the user,
 * such as with vp_confirm, and then call vp_close_window or not. A browser
 * asks by itself, and its page stays. */
void vp_unsaved(VpUi *ui);
int32_t vp_close_asked(VpUi *ui);
void vp_close_window(VpUi *ui);

/* A window over the page. What follows goes inside, until vp_close. Close it
 * when vp_dismissed says so. */
uint32_t vp_dialog(VpUi *ui, const char *key, const char *title, float width);
/* Explains a keyed element while the pointer rests on it. */
void vp_tooltip(VpUi *ui, uint32_t id, const char *text);
/* A list of any length. Only the rows on screen are built:
 *
 *     VpList list = {.name = "Walls", .count = count, .row_height = 32};
 *     vp_list(ui, "walls", &list);
 *     for (size_t i = list.first; i < list.end; i++) {
 *         vp_list_row(ui, &list, walls[i].id, i);
 *         vp_add(ui, NULL, &(VpNode){.kind = VP_TEXT, .label = walls[i].name});
 *         vp_close(ui);
 *     }
 *     vp_list_close(ui, &list);
 *
 * It fills the space left in the column around it. Send it "scroll" events. */
typedef struct VpList {
    const char *name;
    size_t count;
    float row_height;
    uint32_t id;       /* Set by vp_list, with the ones below. */
    size_t first, end;
    void *rows;
} VpList;
void vp_list(VpUi *ui, const char *key, VpList *list);
uint32_t vp_list_row(VpUi *ui, const VpList *list, uint64_t key, size_t index);
void vp_list_close(VpUi *ui, const VpList *list);

/* A table of any length. Only the cells on screen are built. The app sorts and
 * filters its data, and knows what is selected:
 *
 *     static const VpColumn columns[] = {
 *         {.title = "Name", .flex = 1, .min = 120}, {.title = "Height", .width = 90, .flags = VP_COLUMN_RIGHT}};
 *     VpTable table = {.name = "Walls", .columns = columns, .column_count = 2, .count = count, .sort = VP_NONE, .current = VP_NONE};
 *     vp_table(ui, "walls", &table);
 *     for (size_t i = table.first; i < table.end; i++) {
 *         vp_table_row(&table, walls[i].id, i, walls[i].id == selected);
 *         for (size_t s = 0; s < table.shown_count; s++) {
 *             size_t c = table.shown[s];
 *             if (c == 0) vp_cell_text(&table, c, walls[i].name);
 *             if (c == 1) walls[i].height = vp_cell_number(&table, c, &(VpNumber){.value = walls[i].height, .format = &vp_feet_inches});
 *         }
 *         vp_table_row_end(&table);
 *     }
 *     VpTableDone done;
 *     vp_table_done(&table, &done);
 *     if (done.pick) selected = walls[done.first].id;
 *
 * Arrow keys move by cell. Enter, F2, a double click or typing changes one. */
enum VpColumnFlag {
    VP_COLUMN_RIGHT = 1,    /* Text against the right side, for numbers. */
    VP_COLUMN_HIDDEN = 2,
    VP_COLUMN_UNSORTED = 4  /* A click on the title does not ask to sort. */
};
typedef struct VpColumn {
    const char *title;
    float width;  /* Or: */
    float flex;   /* a share of what is left. If both are zero, as wide as its text. */
    float min;
    uint32_t flags;
} VpColumn;
/* A row of an outline. Those that belong to it come after it, one level further
 * in, and only while it is open. */
typedef struct VpOutline {
    uint32_t level;
    uint32_t branch; /* It has rows of its own, now or when opened. */
    uint32_t open;
} VpOutline;
typedef struct VpTable {
    const char *name;
    const VpColumn *columns; /* Also the hidden ones. At most 64. */
    size_t column_count, count;
    float row_height;        /* Zero for the usual one. */
    size_t sort;             /* The column that the app sorted by, or VP_NONE. */
    uint32_t down, multiple; /* Sorted from large to small; several rows can be selected. */
    size_t current;          /* Where the current row is now, if the app keeps track of it, or VP_NONE. */
    const char *empty;       /* What to show without rows, or null. */
    const VpItem *menu;      /* What can be done with the selected rows, for a "menu" event, or null. */
    size_t menu_count;
    const VpOutline *outline; /* One for each row, if some belong to others, or null. */
    uint32_t id;             /* Set by vp_table, with the ones below. */
    size_t first, end;
    const size_t *shown;     /* The columns to build in each row. */
    size_t shown_count;
    void *state;
} VpTable;
typedef struct VpTableDone {
    size_t sort;           /* Sort by this column, or VP_NONE. */
    uint32_t down;
    uint32_t pick;         /* Rows first to last are now selected, and no others. */
    uint32_t toggle;       /* With pick: change these, and leave the others. */
    size_t first, last, at; /* `at` is the current row. */
    size_t command;        /* The item chosen in the menu, or VP_NONE. */
    size_t open;           /* Enter or a double click where there is nothing to change, or VP_NONE. */
    size_t resized;        /* This column is now this wide, or VP_NONE. */
    float width;
    size_t branch;         /* This row is now open or closed, or VP_NONE. Do this last: it moves the others. */
    uint32_t branch_open;
} VpTableDone;
void vp_table(VpUi *ui, const char *key, VpTable *table);
void vp_table_row(const VpTable *table, uint64_t key, size_t index, uint32_t selected);
void vp_table_row_end(const VpTable *table);
void vp_cell_text(const VpTable *table, size_t column, const char *text);
/* Text and numbers to change. They return the value, new or not. */
const char *vp_cell_edit(const VpTable *table, size_t column, const char *text);
double vp_cell_number(const VpTable *table, size_t column, const VpNumber *number);
/* Any controls, until vp_cell_end. With vp_cell_editing they are there only
 * while the user changes the cell. Build text if it returns zero. */
void vp_cell(const VpTable *table, size_t column);
void vp_cell_end(const VpTable *table);
int32_t vp_cell_editing(const VpTable *table, size_t column);
void vp_table_done(const VpTable *table, VpTableDone *done);
static inline int32_t vp_button(VpUi *ui, const char *key, const char *label) {
    VpNode node = {0};
    node.kind = VP_BUTTON;
    node.label = label;
    return vp_clicked(ui, vp_add(ui, key, &node));
}

#ifdef __cplusplus
}
#endif
#endif
