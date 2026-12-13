#ifndef PRINK_H
#define PRINK_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Opaque ink document handle (owned by prink_new / prink_load, freed with
// prink_free). All functions are null-safe; count getters return UINT32_MAX
// on a null handle.
typedef struct PrInkDocument PrInkDocument;

PrInkDocument *prink_new(void);
void prink_free(PrInkDocument *doc);

// --- Stroke lifecycle -------------------------------------------------------
// Coordinates are in "display page points": origin at the top-left of the
// displayed page (after display rotation), y down. The exporter converts to
// native PDF space with prink_display_to_pdf.

uint64_t prink_begin_stroke(PrInkDocument *doc, uint32_t page, uint32_t color_argb,
                              float base_width, float opacity, uint64_t start_time_ms);
// Returns total point count, or -1 on error.
int32_t prink_extend_stroke(PrInkDocument *doc, uint64_t stroke_id,
                              const float *xs, const float *ys,
                              const float *pressures, const uint32_t *t_ms,
                              uint32_t count);
// Update an existing sample in a live stroke (for Apple Pencil estimated
// property updates). Returns 0 on success, -1 on error.
int32_t prink_update_stroke_sample(PrInkDocument *doc, uint64_t stroke_id,
                                   uint32_t sample_index, float x, float y,
                                   float pressure);
// Pen-up: smooth + simplify (epsilon in page points) + record undo.
int32_t prink_finalize_stroke(PrInkDocument *doc, uint64_t stroke_id, float epsilon);
int32_t prink_cancel_stroke(PrInkDocument *doc, uint64_t stroke_id);

uint32_t prink_stroke_page(PrInkDocument *doc, uint64_t stroke_id);
uint32_t prink_stroke_color(PrInkDocument *doc, uint64_t stroke_id);  // 0xAARRGGBB
float prink_stroke_base_width(PrInkDocument *doc, uint64_t stroke_id);
float prink_stroke_opacity(PrInkDocument *doc, uint64_t stroke_id);
uint32_t prink_stroke_point_count(PrInkDocument *doc, uint64_t stroke_id);
// Copy-out: writes only if capacity >= count, otherwise returns the count.
uint32_t prink_stroke_points(PrInkDocument *doc, uint64_t stroke_id,
                               float *out_x, float *out_y,
                               float *out_pressure, float *out_width,
                               uint32_t capacity);
// out4 receives minX, minY, maxX, maxY in page points.
int32_t prink_stroke_bounds(PrInkDocument *doc, uint64_t stroke_id, float *out4);

// --- Queries ----------------------------------------------------------------
uint32_t prink_page_stroke_ids(PrInkDocument *doc, uint32_t page,
                                 uint64_t *out_ids, uint32_t capacity);
uint32_t prink_visible_stroke_ids(PrInkDocument *doc, uint32_t page,
                                    float min_x, float min_y, float max_x, float max_y,
                                    uint64_t *out_ids, uint32_t capacity);
uint32_t prink_stroke_count(PrInkDocument *doc);
uint64_t prink_version(PrInkDocument *doc);

// --- Editing ----------------------------------------------------------------
uint32_t prink_erase_at(PrInkDocument *doc, uint32_t page, float x, float y, float radius);
uint32_t prink_erase_segment(PrInkDocument *doc, uint32_t page,
                             float x0, float y0, float x1, float y1,
                             float radius, int32_t merge_undo);
uint32_t prink_clear_page(PrInkDocument *doc, uint32_t page);
uint64_t prink_undo(PrInkDocument *doc);
uint64_t prink_redo(PrInkDocument *doc);
int32_t prink_can_undo(PrInkDocument *doc);
int32_t prink_can_redo(PrInkDocument *doc);

// --- Persistence ------------------------------------------------------------
int32_t prink_save(PrInkDocument *doc, const char *path);
PrInkDocument *prink_load(const char *path);  // NULL on error (see prink_last_error)
uint32_t prink_last_error(char *buf, uint32_t capacity);

// --- Stateless helpers ------------------------------------------------------
// Smooth + simplify a predicted-touch tail. Returns required count if the
// output capacity is too small.
uint32_t prink_smooth_preview(const float *xs, const float *ys, uint32_t count,
                                float epsilon, float *out_x, float *out_y,
                                uint32_t capacity);
// In-place display -> native PDF coordinates (page_w/h are the un-rotated
// box size; rotation is the clockwise display rotation 0/90/180/270).
int32_t prink_display_to_pdf(float *xs, float *ys, uint32_t count,
                               float page_w, float page_h, int32_t rotation_deg);

// String helpers (pair prink_string_dup with prink_string_free).
char *prink_string_dup(const char *s);
void prink_string_free(char *s);

#ifdef __cplusplus
}
#endif

#endif  // PRINK_H
