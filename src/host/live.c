/* A machine for a host without the editor or the plugin (host/live.h).
 *
 * SPDX-License-Identifier: BSD-3-Clause
 */
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include "host/build.h"
#include "host/glass.h"
#include "host/live.h"
#include "host/resample.h"
#include "host/volume.h"

#define BLOCK 64                  /* machine frames rendered per pull */
#define QUEUE 16384               /* bytes of MIDI waiting for the next render */
#define GLASS_EVERY_MS 50         /* the glass drawn again at most this often, while it is read */
#define GLASS_READ_MS 1000        /* ... and only this long after it was last read */

struct scemu_live
{
	char model[32];
	char rom_dir[1024];
	uint32_t out_rate;
	void *nvram;          /* the battery memory to boot with, NULL for none; freed by the boot */
	size_t nvram_size;

	/* the machine, the render's; the boot holds `lock` until it has started */
	pthread_mutex_t lock;
	pthread_t boot;
	bool booting;
	scemu_t *m;
	resample_t *rs;
	int32_t raw[2][2 * BLOCK];
	float staged[2 * BLOCK];
	float out[2 * 4096];
	_Atomic int status;
	char error[256];
	_Atomic float gain;

	/* MIDI from any thread: [port, length low, length high, bytes...] */
	pthread_mutex_t queue_lock;
	uint8_t queue[QUEUE];
	size_t queued;
	uint8_t taken[QUEUE];

	/* the glass: drawn by the render into `back`, handed to readers in `front` */
	pthread_mutex_t glass_lock;
	_Atomic int glass_pitch;
	_Atomic uint64_t glass_read_frame;
	uint64_t frames;
	uint64_t glass_drawn_frame;
	uint8_t *back, *front;
	size_t glass_bytes;
	int glass_width, glass_height;
	uint32_t generation;
};

static size_t source(void *user, const float **frames, size_t want)
{
	scemu_live_t *l = user;
	size_t n = BLOCK;
	if (want && want < n)
		n = want;
	int32_t *out[SCEMU_MAX_OUTPUTS] = { l->raw[0], NULL };
	scemu_render(l->m, out, n);
	const float scale = atomic_load(&l->gain) * (1.0f / 8388608);
	for (size_t k = 0; k < 2 * n; k++)
		l->staged[k] = (float)l->raw[0][k] * scale;
	*frames = l->staged;
	return n;
}

static void *boot(void *user)
{
	scemu_live_t *l = user;
	scemu_build_t b;
	memset(&b, 0, sizeof b);
	b.model = l->model;
	b.romdir = l->rom_dir;
	b.config.sh2_interpreter = true;   /* no code made at run time */
	b.computer = -1;
	b.factory = SCEMU_FACTORY_BLANK;
	b.nvram = l->nvram;
	b.nvram_size = l->nvram_size;
	scemu_built_t built;
	memset(&built, 0, sizeof built);
	char err[256] = "";
	scemu_t *m = scemu_build_open(&b, &built, err, sizeof err);
	if (!m && l->nvram)
	{
		/* a memory this machine does not take (another size): booted as without it */
		b.nvram = NULL;
		b.nvram_size = 0;
		memset(&built, 0, sizeof built);
		err[0] = 0;
		m = scemu_build_open(&b, &built, err, sizeof err);
	}
	free(l->nvram);
	l->nvram = NULL;
	if (m && !scemu_build_start(m, &b, &built))
	{
		snprintf(err, sizeof err, "the %s's factory reset did not complete", l->model);
		scemu_destroy(m);
		m = NULL;
	}
	if (m)
	{
		l->m = m;
		l->rs = resample_open(scemu_sample_rate(m), l->out_rate, 2, source, l);
		if (!l->rs)
			snprintf(err, sizeof err, "no resampler from %u Hz to %u Hz", scemu_sample_rate(m), l->out_rate);
	}
	if (!l->rs)
	{
		snprintf(l->error, sizeof l->error, "%s", *err ? err : "the machine could not be made");
		atomic_store(&l->status, SCEMU_LIVE_FAILED);
	}
	else
		atomic_store(&l->status, SCEMU_LIVE_READY);
	pthread_mutex_unlock(&l->lock);
	return NULL;
}

bool scemu_live_found(const char *model, const char *rom_dir, char *text, size_t size)
{
	char none[1];
	return scemu_files_status(model, rom_dir, NULL, 0, text ? text : none, text ? size : sizeof none);
}

scemu_live_t *scemu_live_open(const char *model, const char *rom_dir, uint32_t out_rate)
{
	return scemu_live_open_nvram(model, rom_dir, out_rate, NULL, 0);
}

scemu_live_t *scemu_live_open_nvram(const char *model, const char *rom_dir, uint32_t out_rate,
                                    const void *nvram, size_t nvram_size)
{
	scemu_live_t *l = calloc(1, sizeof *l);
	if (!l)
		return NULL;
	if (nvram && nvram_size && (l->nvram = malloc(nvram_size)) != NULL)
	{
		memcpy(l->nvram, nvram, nvram_size);
		l->nvram_size = nvram_size;
	}
	snprintf(l->model, sizeof l->model, "%s", model ? model : "");
	snprintf(l->rom_dir, sizeof l->rom_dir, "%s", rom_dir ? rom_dir : "");
	l->out_rate = out_rate ? out_rate : 48000;
	pthread_mutex_init(&l->lock, NULL);
	pthread_mutex_init(&l->queue_lock, NULL);
	pthread_mutex_init(&l->glass_lock, NULL);
	atomic_store(&l->gain, (float)scemu_volume_gain(l->model, scemu_volume_default(l->model)));
	atomic_store(&l->status, SCEMU_LIVE_BOOTING);
	/* held by the boot until the machine has started: the render meanwhile is silent */
	pthread_mutex_lock(&l->lock);
	if (pthread_create(&l->boot, NULL, boot, l) != 0)
	{
		snprintf(l->error, sizeof l->error, "no thread to boot on");
		atomic_store(&l->status, SCEMU_LIVE_FAILED);
		pthread_mutex_unlock(&l->lock);
	}
	else
		l->booting = true;
	return l;
}

size_t scemu_live_nvram(scemu_live_t *l, void *buffer, size_t size)
{
	if (!l || atomic_load(&l->status) != SCEMU_LIVE_READY)
		return 0;
	pthread_mutex_lock(&l->lock);
	size_t need = l->m ? scemu_nvram_size(l->m) : 0;
	if (buffer && need && size >= need)
		need = scemu_nvram_get(l->m, buffer, need);
	pthread_mutex_unlock(&l->lock);
	return need;
}

void scemu_live_close(scemu_live_t *l)
{
	if (!l)
		return;
	if (l->booting)
		pthread_join(l->boot, NULL);
	free(l->nvram);
	pthread_mutex_lock(&l->lock);
	resample_close(l->rs);
	if (l->m)
		scemu_destroy(l->m);
	pthread_mutex_unlock(&l->lock);
	pthread_mutex_destroy(&l->lock);
	pthread_mutex_destroy(&l->queue_lock);
	pthread_mutex_destroy(&l->glass_lock);
	free(l->back);
	free(l->front);
	free(l);
}

scemu_live_status_t scemu_live_status(const scemu_live_t *l)
{
	return l ? (scemu_live_status_t)atomic_load(&l->status) : SCEMU_LIVE_FAILED;
}

const char *scemu_live_error(const scemu_live_t *l)
{
	return l && atomic_load(&l->status) == SCEMU_LIVE_FAILED ? l->error : "";
}

void scemu_live_set_gain(scemu_live_t *l, float gain)
{
	if (l)
		atomic_store(&l->gain, gain);
}

bool scemu_live_midi(scemu_live_t *l, int port, const uint8_t *bytes, size_t count)
{
	if (!l || !bytes || !count || count > 0xffff || port < 0 || port > 255)
		return false;
	pthread_mutex_lock(&l->queue_lock);
	const bool fits = l->queued + 3 + count <= QUEUE;
	if (fits)
	{
		uint8_t *at = l->queue + l->queued;
		at[0] = (uint8_t)port;
		at[1] = (uint8_t)count;
		at[2] = (uint8_t)(count >> 8);
		memcpy(at + 3, bytes, count);
		l->queued += 3 + count;
	}
	pthread_mutex_unlock(&l->queue_lock);
	return fits;
}

/* the queue handed to the machine; what cannot be taken now waits for the next render */
static void deliver(scemu_live_t *l)
{
	if (pthread_mutex_trylock(&l->queue_lock) != 0)
		return;
	const size_t n = l->queued;
	memcpy(l->taken, l->queue, n);
	l->queued = 0;
	pthread_mutex_unlock(&l->queue_lock);
	for (size_t at = 0; at + 3 <= n;)
	{
		const size_t count = (size_t)l->taken[at + 1] | (size_t)l->taken[at + 2] << 8;
		scemu_midi_write(l->m, l->taken[at], l->taken + at + 3, count, 0);
		at += 3 + count;
	}
}

/* the glass drawn again into the front buffer, while someone reads it */
static void draw_glass(scemu_live_t *l)
{
	const int pitch = atomic_load(&l->glass_pitch);
	const uint64_t read = atomic_load(&l->glass_read_frame);
	const uint64_t every = (uint64_t)l->out_rate * GLASS_EVERY_MS / 1000;
	if (!pitch || l->frames - read > (uint64_t)l->out_rate * GLASS_READ_MS / 1000 ||
	    l->frames - l->glass_drawn_frame < every)
		return;
	l->glass_drawn_frame = l->frames;
	int width = 0, height = 0;
	scemu_live_glass_size(l->model, pitch, &width, &height);
	const size_t bytes = (size_t)width * height * 4;
	if (!bytes || bytes > (size_t)SCEMU_GLASS_PIXELS * 4)
		return;
	if (bytes != l->glass_bytes)
	{
		/* a new size: the buffers made under the readers' lock, once */
		if (pthread_mutex_trylock(&l->glass_lock) != 0)
			return;
		free(l->back);
		free(l->front);
		l->back = calloc(1, bytes);
		l->front = calloc(1, bytes);
		l->glass_bytes = l->back && l->front ? bytes : 0;
		pthread_mutex_unlock(&l->glass_lock);
		if (!l->glass_bytes)
			return;
	}
	int w = 0, h = 0;
	if (!scemu_glass(l->m, l->model, (l->frames / (l->out_rate / 2 + 1)) & 1, pitch, true, l->back, &w, &h) ||
	    (size_t)w * h * 4 != bytes)
		return;
	if (pthread_mutex_trylock(&l->glass_lock) != 0)
		return;
	uint8_t *t = l->front;
	l->front = l->back;
	l->back = t;
	l->glass_width = w;
	l->glass_height = h;
	l->generation++;
	pthread_mutex_unlock(&l->glass_lock);
}

void scemu_live_render(scemu_live_t *l, float *left, float *right, size_t frames)
{
	size_t done = 0;
	if (l && atomic_load(&l->status) == SCEMU_LIVE_READY && pthread_mutex_trylock(&l->lock) == 0)
	{
		deliver(l);
		while (done < frames)
		{
			size_t n = frames - done;
			if (n > sizeof l->out / sizeof l->out[0] / 2)
				n = sizeof l->out / sizeof l->out[0] / 2;
			const size_t made = resample_read(l->rs, l->out, n);
			for (size_t k = 0; k < made; k++)
			{
				left[done + k] = l->out[2 * k];
				right[done + k] = l->out[2 * k + 1];
			}
			done += made;
			if (made < n)
				break;
		}
		l->frames += frames;
		draw_glass(l);
		pthread_mutex_unlock(&l->lock);
	}
	for (; done < frames; done++)
		left[done] = right[done] = 0;
}

void scemu_live_glass_size(const char *model, int pitch, int *width, int *height)
{
	*width = *height = 0;
	scemu_glass_size_at(model, pitch, width, height);
}

bool scemu_live_glass(scemu_live_t *l, int pitch, uint8_t *rgba, size_t size, int *width, int *height,
                      uint32_t *generation)
{
	if (!l || pitch < 1 || pitch > SCEMU_GLASS_PITCH_MAX)
		return false;
	atomic_store(&l->glass_pitch, pitch);
	atomic_store(&l->glass_read_frame, l->frames);
	pthread_mutex_lock(&l->glass_lock);
	const bool ok = l->front && l->generation && l->glass_bytes <= size;
	if (ok)
	{
		memcpy(rgba, l->front, l->glass_bytes);
		*width = l->glass_width;
		*height = l->glass_height;
		*generation = l->generation;
	}
	pthread_mutex_unlock(&l->glass_lock);
	return ok;
}
