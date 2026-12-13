/* A machine for a host without the editor or the plugin, such as an iOS app: opened from a ROM set's folder and
 * booted on a thread of its own, rendered at the host's rate as float stereo (the MIX), MIDI taken from any thread
 * for the next render, and the display read as the editor's glass draws it.  No windows, files written or code made
 * at run time (the interpreters run: an iOS app may make none).  Not the library's.
 *
 * SPDX-License-Identifier: BSD-3-Clause
 */
#ifndef SCEMU_LIVE_H
#define SCEMU_LIVE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct scemu_live scemu_live_t;

typedef enum scemu_live_status
{
	SCEMU_LIVE_BOOTING,     /* loading and booting: silence, MIDI dropped */
	SCEMU_LIVE_READY,       /* it sounds */
	SCEMU_LIVE_FAILED       /* its ROM set was not found or did not boot: scemu_live_error says why */
} scemu_live_status_t;

/* Whether `rom_dir` holds the model's whole ROM set (found by content); what it lacks or has in `text` (`size`
 * bytes), as the ROM sets page says it. */
bool scemu_live_found(const char *model, const char *rom_dir, char *text, size_t size);

/* The model (by its set's name, "sc55") from the ROM set found by content in `rom_dir`, rendered at `out_rate`.
 * It loads and boots on a thread of its own; NULL only where memory runs out. */
scemu_live_t *scemu_live_open(const char *model, const char *rom_dir, uint32_t out_rate);
/* The same with the battery memory a host kept (scemu_live_nvram's image, `nvram_size` bytes; NULL for none): the
 * machine boots with it, as with its battery, and no factory reset fills it.  An image of another size is left out. */
scemu_live_t *scemu_live_open_nvram(const char *model, const char *rom_dir, uint32_t out_rate,
                                    const void *nvram, size_t nvram_size);
void scemu_live_close(scemu_live_t *l);

scemu_live_status_t scemu_live_status(const scemu_live_t *l);
/* why it failed, "" otherwise */
const char *scemu_live_error(const scemu_live_t *l);

/* `frames` frames into `left` and `right`, at the open's rate; silence while it boots.  Real-time safe: it never waits
 * on a lock another thread may hold long. */
void scemu_live_render(scemu_live_t *l, float *left, float *right, size_t frames);

/* One whole MIDI message (a SysEx with its F0 and F7) for input `port`, played at the next render; from any thread.
 * False where the queue is full or the message does not fit it. */
bool scemu_live_midi(scemu_live_t *l, int port, const uint8_t *bytes, size_t count);

/* The battery memory as it is now (the JV-880's internal patches and performances), for a host to keep: copied into
 * `buffer` where it holds `size` bytes, its size returned (0 before the machine runs, or for a model without one);
 * with `buffer` NULL only the size.  From any thread but the render's; it waits for a render under way. */
size_t scemu_live_nvram(scemu_live_t *l, void *buffer, size_t size);

/* The gain after the machine, 1 for its own level (the VOLUME knob's start for the model, host/volume.h, is the
 * default). */
void scemu_live_set_gain(scemu_live_t *l, float gain);

/* The display as the editor's glass draws it, RGBA, the lit dots alone over a clear glass for the Sound Canvases,
 * `pitch` pixels a dot pitch; its size in *width and *height.  The generation, which changes whenever the glass may
 * have, in *generation.  False before the machine runs, for a model without a glass, or where `rgba` is too small
 * (`size` bytes); scemu_live_glass_size gives what it needs. */
bool scemu_live_glass(scemu_live_t *l, int pitch, uint8_t *rgba, size_t size, int *width, int *height,
                      uint32_t *generation);
void scemu_live_glass_size(const char *model, int pitch, int *width, int *height);

#ifdef __cplusplus
}
#endif

#endif
