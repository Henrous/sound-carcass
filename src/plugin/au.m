/*
 * scemu.component: the plugin as Audio Units v2 (aumu, MusicDevice) on macOS, one component per model.
 *
 * Built without ARC: the instance is a C struct.
 *
 * There is no second plugin here: each unit hosts the CLAP plugin of its model, built into the same binary
 * (clap.c), and only turns the AU's calls into CLAP's. The machine, its load, its state and its window are the
 * CLAP plugin's; this file is the AU side of the host interface and a small CLAP host.
 *
 * The AUv2 wiring is a fixed table and is written out here, without Apple's AudioUnitSDK. Its shape, and the
 * property rules auval holds a unit to, follow S-MU2000's src/au/plugin.cpp (BSD-3-Clause, (c) 2026 tarboh),
 * which XGMidi JamStation already hosts in process the same way: dlopen the binary, AudioComponentRegister its
 * factory, no installation needed. Its contract, kept here:
 *   - the factory, ScemuAUFactory, is exported and serves every model; the subtype picks the model
 *   - SCEMU_ROMS in the environment names the ROM sets' folder before the settings' (host/conf.c)
 *   - MIDI: to MIDI IN A, or to the port kScemuAUProperty_MIDIPort sets; a MIDI 1.0 event list's message with a
 *     UMP group other than 0 to that group's port. AVAudioUnit's scheduleMIDIEventBlock does not carry its cable
 *     into an AUv2 (each event comes in group 0, measured), so a host that wants IN B sets the property or, as
 *     JamStation does with S-MU2000, plays the keyboard on a second unit
 *   - state: ClassInfo carries the CLAP plugin's whole state (scemu-state)
 *   - the window: CocoaUI, the CLAP plugin's window in an NSView
 *   - the audio input (sampling, the SD-90's inputs) only for a host that asks for it (ElementCount 1 on the
 *     input scope), as S-MU2000 does: a counted bus nobody connects silences an out-of-process host
 */
#import <Cocoa/Cocoa.h>
#import <AudioToolbox/AudioToolbox.h>
#import <AudioToolbox/AUCocoaUIView.h>
#include <CoreMIDI/CoreMIDI.h>
#include <clap/clap.h>
#include <dlfcn.h>
#include <os/log.h>
#include <pthread.h>
#include <stdatomic.h>

#include "au_models.h"
#include "host/conf.h"
#include "host/files.h"

extern const clap_plugin_entry_t clap_entry;
int scemu_clap_status(const clap_plugin_t *plugin);   /* clap.c */
void scemu_clap_error(const clap_plugin_t *plugin, char *text, size_t size);

#define MANUFACTURER 'Scmu'          /* mixed case: auval refuses an all-lowercase one */
#define VERSION 0x00010000
#define ID_PREFIX "net.superctr.sound-carcass."
#define MAX_PORTS 8                  /* audio ports either way */
#define MAX_CH 2
#define MAX_FRAMES_DEFAULT 1156
#define MIDI_EVENTS 1024             /* messages waiting between two blocks */
#define MIDI_ARENA 65536             /* their bytes, sysex included */
#define TIMERS 8
#define LISTENERS 32
#define NOTIFIES 8

/* private properties: the instance for the view, the port the MusicDevice calls go to, and the machine's state
   (UInt32: 0 loading, 1 sounding, 2 its load failed) for a host that waits before it plays */
enum { kScemuAUProperty_Instance = 64000, kScemuAUProperty_MIDIPort = 64001, kScemuAUProperty_Status = 64002,
       kScemuAUProperty_Error = 64003 };

typedef struct
{
	const char *name;
	OSType subtype;
	const char *title;
} model_t;

#define MODEL_ENTRY(name, subtype, title) { name, subtype, title },
static const model_t MODELS[] = { SCEMU_AU_MODELS(MODEL_ENTRY) };
#define MODEL_COUNT (sizeof(MODELS) / sizeof(MODELS[0]))

static os_log_t au_log(void)
{
	static os_log_t log;
	static dispatch_once_t once;
	dispatch_once(&once, ^{ log = os_log_create("net.superctr.sound-carcass", "au"); });
	return log;
}

/* ---------------------------------------------------------------- the MIDI between the host and the block */

typedef struct
{
	uint32_t offset, seq, at, size;
	uint16_t port;
} midi_msg_t;

typedef struct
{
	midi_msg_t msg[MIDI_EVENTS];
	uint32_t count, used;
	uint8_t bytes[MIDI_ARENA];
} midi_queue_t;

/* ---------------------------------------------------------------- the instance */

typedef struct au au_t;

@interface ScemuAUView : NSView
{
@public
	au_t *au;
	bool opened;
}
@end

struct au
{
	AudioComponentPlugInInterface iface;   /* first: the host's `self` is its address */
	AudioComponentInstance instance;
	const model_t *model;
	_Atomic int refs;                      /* the unit and every main-thread call still waiting for it */
	_Atomic bool closed;

	clap_host_t host;
	const clap_plugin_t *plugin;
	const clap_plugin_audio_ports_t *audio_ports;
	const clap_plugin_gui_t *gui;
	const clap_plugin_state_t *state;
	const clap_plugin_timer_support_t *timer_support;
	_Atomic bool callback_wanted;
	NSTimer *timers[TIMERS];
	pthread_t audio_thread;
	_Atomic bool audio_thread_known;

	/* the format and the block */
	AudioStreamBasicDescription format;
	UInt32 max_frames;
	UInt32 render_quality;
	bool initialized, activated, processing;
	int64_t steady;
	uint32_t out_ports, in_ports;
	uint32_t out_ch[MAX_PORTS], in_ch[MAX_PORTS];
	float *scratch;                        /* the ports' channels beyond the host's, max_frames each */
	float *out_ptr[MAX_PORTS][MAX_CH], *in_ptr[MAX_PORTS][MAX_CH];

	/* the input bus, the host's to ask for */
	bool input_bus;
	AURenderCallbackStruct in_cb;
	AudioUnitConnection conn;

	/* MIDI: `in` is the host's side under the lock, `work` the block's */
	pthread_mutex_t midi_lock;
	midi_queue_t *in, *work;
	uint32_t midi_seq;
	_Atomic uint32_t midi_port;           /* the MusicDevice calls' port */
	uint8_t sysex[MAX_PORTS][16384];       /* an event list's sysex across its packets, by group */
	size_t sysex_len[MAX_PORTS];
	clap_event_midi_t *ev_midi;            /* the block's events, MIDI_EVENTS each */
	clap_event_midi_sysex_t *ev_sysex;
	const clap_event_header_t **ev_list;
	uint32_t ev_count;

	/* the host's listeners */
	struct { AudioUnitPropertyID id; AudioUnitPropertyListenerProc proc; void *ref; } listeners[LISTENERS];
	int listener_count;
	struct { AURenderCallback proc; void *ref; } notifies[NOTIFIES];
	int notify_count;

	char preset_name[128];
	__unsafe_unretained ScemuAUView *view;
};

static void au_retain(au_t *au) { atomic_fetch_add(&au->refs, 1); }

static void au_release(au_t *au)
{
	if (atomic_fetch_sub(&au->refs, 1) != 1)
		return;
	free(au->scratch);
	free(au->in);
	free(au->work);
	free(au->ev_midi);
	free(au->ev_sysex);
	free(au->ev_list);
	pthread_mutex_destroy(&au->midi_lock);
	free(au);
}

static void notify_all(au_t *au, AudioUnitPropertyID id, AudioUnitScope scope, AudioUnitElement element)
{
	for (int i = 0; i < au->listener_count; i++)
		if (au->listeners[i].id == id || au->listeners[i].id == 0)
			au->listeners[i].proc(au->listeners[i].ref, au->instance, id, scope, element);
}

/* runs `block` on the main thread, now when this is it */
static void on_main(void (^block)(void))
{
	if (pthread_main_np())
		block();
	else
		dispatch_async(dispatch_get_main_queue(), block);
}

/* ---------------------------------------------------------------- the CLAP host */

static au_t *of(const clap_host_t *h) { return (au_t *)h->host_data; }

static void h_log(const clap_host_t *h, clap_log_severity s, const char *msg)
{
	os_log_with_type(au_log(), s >= CLAP_LOG_ERROR ? OS_LOG_TYPE_ERROR : OS_LOG_TYPE_DEFAULT, "%{public}s: %{public}s",
	                 of(h)->model->title, msg);
}
static const clap_host_log_t ext_log = { h_log };

static bool h_is_main(const clap_host_t *h) { return pthread_main_np() != 0; }
static bool h_is_audio(const clap_host_t *h)
{
	au_t *au = of(h);
	return atomic_load(&au->audio_thread_known) && pthread_equal(pthread_self(), au->audio_thread);
}
static const clap_host_thread_check_t ext_thread = { h_is_main, h_is_audio };

static void h_resize_hints(const clap_host_t *h) {}
static bool h_request_resize(const clap_host_t *h, uint32_t width, uint32_t height)
{
	au_t *au = of(h);
	au_retain(au);
	on_main(^{
		if (!atomic_load(&au->closed) && au->view)
		{
			[au->view setFrameSize:NSMakeSize(width, height)];
			if (au->gui)
				au->gui->set_size(au->plugin, width, height);
		}
		au_release(au);
	});
	return true;
}
static bool h_request_show(const clap_host_t *h) { return false; }
static bool h_request_hide(const clap_host_t *h) { return false; }
static void h_closed(const clap_host_t *h, bool destroyed) {}
static const clap_host_gui_t ext_gui = { h_resize_hints, h_request_resize, h_request_show, h_request_hide, h_closed };

static bool h_register_timer(const clap_host_t *h, uint32_t period_ms, clap_id *id)
{
	au_t *au = of(h);
	if (!au->timer_support || !pthread_main_np())
		return false;
	for (clap_id i = 0; i < TIMERS; i++)
		if (!au->timers[i])
		{
			const clap_plugin_t *plugin = au->plugin;
			const clap_plugin_timer_support_t *t = au->timer_support;
			au->timers[i] = [NSTimer timerWithTimeInterval:period_ms / 1000.0 repeats:YES block:^(NSTimer *timer) {
				t->on_timer(plugin, i);
			}];
			/* on while a menu is open or a window is dragged too */
			[[NSRunLoop mainRunLoop] addTimer:au->timers[i] forMode:NSRunLoopCommonModes];
			*id = i;
			return true;
		}
	return false;
}
static bool h_unregister_timer(const clap_host_t *h, clap_id id)
{
	au_t *au = of(h);
	if (id >= TIMERS || !au->timers[id])
		return false;
	[au->timers[id] invalidate];
	au->timers[id] = nil;
	return true;
}
static const clap_host_timer_support_t ext_timer = { h_register_timer, h_unregister_timer };

static void h_mark_dirty(const clap_host_t *h) {}
static const clap_host_state_t ext_state = { h_mark_dirty };
static void h_rescan(const clap_host_t *h, clap_param_rescan_flags f) {}
static void h_clear(const clap_host_t *h, clap_id id, clap_param_clear_flags f) {}
static void h_flush(const clap_host_t *h) {}
static const clap_host_params_t ext_params = { h_rescan, h_clear, h_flush };
static void h_latency_changed(const clap_host_t *h) {}
static const clap_host_latency_t ext_latency = { h_latency_changed };

static const void *h_extension(const clap_host_t *h, const char *id)
{
	if (!strcmp(id, CLAP_EXT_LOG)) return &ext_log;
	if (!strcmp(id, CLAP_EXT_THREAD_CHECK)) return &ext_thread;
	if (!strcmp(id, CLAP_EXT_GUI)) return &ext_gui;
	if (!strcmp(id, CLAP_EXT_TIMER_SUPPORT)) return &ext_timer;
	if (!strcmp(id, CLAP_EXT_STATE)) return &ext_state;
	if (!strcmp(id, CLAP_EXT_PARAMS)) return &ext_params;
	if (!strcmp(id, CLAP_EXT_LATENCY)) return &ext_latency;
	return NULL;
}

static void h_request_restart(const clap_host_t *h) {}
static void h_request_process(const clap_host_t *h) {}

/* the plugin's main-thread work (the machine taken over once loaded), on the main queue */
static void h_request_callback(const clap_host_t *h)
{
	au_t *au = of(h);
	if (atomic_exchange(&au->callback_wanted, true))
		return;
	au_retain(au);
	dispatch_async(dispatch_get_main_queue(), ^{
		atomic_store(&au->callback_wanted, false);
		if (!atomic_load(&au->closed))
			au->plugin->on_main_thread(au->plugin);
		au_release(au);
	});
}

/* ---------------------------------------------------------------- the plugin's lifecycle */

static AudioStreamBasicDescription default_format(void)
{
	AudioStreamBasicDescription f = { 0 };
	f.mSampleRate = 44100;
	f.mFormatID = kAudioFormatLinearPCM;
	f.mFormatFlags = (AudioFormatFlags)kAudioFormatFlagsNativeFloatPacked | (AudioFormatFlags)kAudioFormatFlagIsNonInterleaved;
	f.mChannelsPerFrame = 2;
	f.mBitsPerChannel = 32;
	f.mFramesPerPacket = 1;
	f.mBytesPerFrame = 4;
	f.mBytesPerPacket = 4;
	return f;
}

/* the ports' buffers for max_frames: each channel the host does not hand over has its own scratch */
static bool buffers_make(au_t *au)
{
	free(au->scratch);
	const size_t channels = (size_t)MAX_PORTS * MAX_CH * 2;
	au->scratch = calloc(channels * au->max_frames, sizeof(float));
	if (!au->scratch)
		return false;
	size_t at = 0;
	for (int p = 0; p < MAX_PORTS; p++)
		for (int c = 0; c < MAX_CH; c++)
		{
			au->out_ptr[p][c] = au->scratch + at++ * au->max_frames;
			au->in_ptr[p][c] = au->scratch + at++ * au->max_frames;
		}
	return true;
}

static bool plugin_activate(au_t *au)
{
	if (au->activated)
		return true;
	if (!buffers_make(au))
		return false;
	if (!au->plugin->activate(au->plugin, au->format.mSampleRate, 1, au->max_frames))
		return false;
	au->activated = true;
	au->processing = false;
	return true;
}

static void plugin_deactivate(au_t *au)
{
	if (!au->activated)
		return;
	if (au->processing)
		au->plugin->stop_processing(au->plugin);
	au->processing = false;
	au->plugin->deactivate(au->plugin);
	au->activated = false;
}

/* ---------------------------------------------------------------- MIDI in */

/* SCEMU_AU_TRACE=1: each message the host hands over, with its port, on stderr */
static bool trace(void)
{
	static int on = -1;
	if (on < 0)
		on = getenv("SCEMU_AU_TRACE") && *getenv("SCEMU_AU_TRACE") == '1';
	return on;
}

static void midi_queue(au_t *au, uint32_t offset, uint16_t port, const uint8_t *bytes, uint32_t size)
{
	if (!size)
		return;
	if (trace())
		fprintf(stderr, "[scemu au %s] MIDI to port %u at %u: %02x %02x %02x (%u bytes)\n", au->model->name, port, offset, bytes[0],
		        size > 1 ? bytes[1] : 0, size > 2 ? bytes[2] : 0, size);
	pthread_mutex_lock(&au->midi_lock);
	midi_queue_t *q = au->in;
	if (q->count < MIDI_EVENTS && q->used + size <= MIDI_ARENA)
	{
		midi_msg_t *m = &q->msg[q->count++];
		*m = (midi_msg_t){ offset, au->midi_seq++, q->used, size, port };
		memcpy(q->bytes + q->used, bytes, size);
		q->used += size;
	}
	pthread_mutex_unlock(&au->midi_lock);
}

static int msg_order(const void *a, const void *b)
{
	const midi_msg_t *x = a, *y = b;
	if (x->offset != y->offset)
		return x->offset < y->offset ? -1 : 1;
	return x->seq < y->seq ? -1 : x->seq > y->seq;
}

/* the waiting messages as the block's CLAP events, in time order; a busy lock leaves them to the next block */
static void midi_take(au_t *au, UInt32 frames)
{
	au->work->count = au->work->used = 0;
	if (pthread_mutex_trylock(&au->midi_lock) == 0)
	{
		midi_queue_t *t = au->in;
		au->in = au->work;
		au->work = t;
		pthread_mutex_unlock(&au->midi_lock);
	}
	midi_queue_t *q = au->work;
	if (q->count > 1)
		qsort(q->msg, q->count, sizeof(q->msg[0]), msg_order);
	au->ev_count = 0;
	for (uint32_t i = 0; i < q->count; i++)
	{
		const midi_msg_t *m = &q->msg[i];
		const uint32_t time = m->offset < frames ? m->offset : frames - 1;
		const uint8_t *b = q->bytes + m->at;
		if (b[0] == 0xf0)
		{
			clap_event_midi_sysex_t *e = &au->ev_sysex[i];
			*e = (clap_event_midi_sysex_t){ { sizeof(*e), time, CLAP_CORE_EVENT_SPACE_ID, CLAP_EVENT_MIDI_SYSEX, 0 },
			                                m->port, b, m->size };
			au->ev_list[au->ev_count++] = &e->header;
		}
		else
		{
			clap_event_midi_t *e = &au->ev_midi[i];
			*e = (clap_event_midi_t){ { sizeof(*e), time, CLAP_CORE_EVENT_SPACE_ID, CLAP_EVENT_MIDI, 0 }, m->port, { 0 } };
			memcpy(e->data, b, m->size < 3 ? m->size : 3);
			au->ev_list[au->ev_count++] = &e->header;
		}
	}
}

static uint32_t ev_size(const clap_input_events_t *l) { return ((const au_t *)l->ctx)->ev_count; }
static const clap_event_header_t *ev_get(const clap_input_events_t *l, uint32_t i)
{
	const au_t *au = l->ctx;
	return i < au->ev_count ? au->ev_list[i] : NULL;
}
/* the machine's MIDI OUT: an AUv2 has no way out for it here, so it is let go */
static bool ev_push(const clap_output_events_t *l, const clap_event_header_t *e) { return true; }

/* ---------------------------------------------------------------- render */

static OSStatus pull_input(au_t *au, UInt32 frames, const AudioTimeStamp *ts)
{
	for (uint32_t p = 0; p < au->in_ports && p < MAX_PORTS; p++)
		for (int c = 0; c < MAX_CH; c++)
			memset(au->in_ptr[p][c], 0, frames * sizeof(float));
	if (!au->input_bus || !au->in_cb.inputProc || !au->in_ports)
		return noErr;
	struct { AudioBufferList list; AudioBuffer second; } bl = { 0 };
	bl.list.mNumberBuffers = 2;
	bl.list.mBuffers[0] = (AudioBuffer){ 1, frames * sizeof(float), au->in_ptr[0][0] };
	bl.second = (AudioBuffer){ 1, frames * sizeof(float), au->in_ptr[0][1] };
	AudioUnitRenderActionFlags f = 0;
	AudioTimeStamp at = ts ? *ts : (AudioTimeStamp){ 0 };
	if (!(at.mFlags & kAudioTimeStampSampleTimeValid))
	{
		at.mSampleTime = 0;
		at.mFlags |= kAudioTimeStampSampleTimeValid;
	}
	const OSStatus rc = au->in_cb.inputProc(au->in_cb.inputProcRefCon, &f, &at, 0, frames, &bl.list);
	if (rc != noErr)
		for (int c = 0; c < MAX_CH; c++)
			memset(au->in_ptr[0][c], 0, frames * sizeof(float));
	return rc;
}

static void tell_notifies(au_t *au, AudioUnitRenderActionFlags phase, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *ts,
                          UInt32 frames, AudioBufferList *io)
{
	for (int i = 0; i < au->notify_count; i++)
	{
		AudioUnitRenderActionFlags f = phase;
		au->notifies[i].proc(au->notifies[i].ref, &f, ts, 0, frames, io);
		if (flags && phase == kAudioUnitRenderAction_PreRender)
			*flags |= f;
	}
}

static OSStatus au_render(void *self, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *ts, UInt32 bus, UInt32 frames,
                          AudioBufferList *io)
{
	au_t *au = self;
	if (!au || !io)
		return kAudio_ParamError;
	if (!au->initialized)
		return kAudioUnitErr_Uninitialized;
	if (bus != 0)
		return kAudioUnitErr_InvalidElement;
	if (frames > au->max_frames)
		return kAudioUnitErr_TooManyFramesToProcess;
	if (!frames || !io->mNumberBuffers)
		return noErr;
	if (!atomic_load(&au->audio_thread_known))
	{
		au->audio_thread = pthread_self();
		atomic_store(&au->audio_thread_known, true);
	}
	tell_notifies(au, kAudioUnitRenderAction_PreRender, flags, ts, frames, io);

	/* the output: the host's buffers where they are non-interleaved and given, the scratch otherwise */
	const bool interleaved = io->mNumberBuffers == 1 && io->mBuffers[0].mNumberChannels > 1;
	float *host_ch[MAX_CH] = { NULL, NULL };
	if (!interleaved)
		for (UInt32 c = 0; c < io->mNumberBuffers && c < MAX_CH; c++)
		{
			if (!io->mBuffers[c].mData)
			{
				io->mBuffers[c].mData = au->out_ptr[0][c];
				io->mBuffers[c].mDataByteSize = frames * sizeof(float);
			}
			host_ch[c] = io->mBuffers[c].mData;
		}
	float *ch[MAX_PORTS][MAX_CH];
	clap_audio_buffer_t out[MAX_PORTS], in[MAX_PORTS];
	for (uint32_t p = 0; p < au->out_ports && p < MAX_PORTS; p++)
	{
		for (int c = 0; c < MAX_CH; c++)
			ch[p][c] = p == 0 && host_ch[c] ? host_ch[c] : au->out_ptr[p][c];
		out[p] = (clap_audio_buffer_t){ ch[p], NULL, au->out_ch[p], 0, 0 };
	}
	const OSStatus in_rc = pull_input(au, frames, ts);
	for (uint32_t p = 0; p < au->in_ports && p < MAX_PORTS; p++)
		in[p] = (clap_audio_buffer_t){ au->in_ptr[p], NULL, au->in_ch[p], 0, 0 };

	midi_take(au, frames);
	if (!au->processing)
		au->processing = au->plugin->start_processing(au->plugin);
	const clap_input_events_t in_events = { au, ev_size, ev_get };
	const clap_output_events_t out_events = { au, ev_push };
	const clap_process_t process = { au->steady, frames, NULL, in, out, au->in_ports < MAX_PORTS ? au->in_ports : MAX_PORTS,
	                                 au->out_ports < MAX_PORTS ? au->out_ports : MAX_PORTS, &in_events, &out_events };
	au->plugin->process(au->plugin, &process);
	au->steady += frames;

	if (interleaved && io->mBuffers[0].mData)
	{
		float *dst = io->mBuffers[0].mData;
		const UInt32 n = io->mBuffers[0].mNumberChannels;
		for (UInt32 i = 0; i < frames; i++)
			for (UInt32 c = 0; c < n; c++)
				dst[i * n + c] = au->out_ptr[0][c < MAX_CH ? c : MAX_CH - 1][i];
	}
	if (flags)
		*flags &= ~kAudioUnitRenderAction_OutputIsSilence;
	tell_notifies(au, kAudioUnitRenderAction_PostRender, NULL, ts, frames, io);
	return in_rc;
}

/* ---------------------------------------------------------------- state */

typedef struct
{
	uint8_t *data;
	size_t size, cap;
} grow_t;

static int64_t CLAP_ABI out_write(const clap_ostream_t *s, const void *buffer, uint64_t size)
{
	grow_t *g = s->ctx;
	if (g->size + size > g->cap)
	{
		size_t cap = g->cap ? g->cap : 65536;
		while (cap < g->size + size)
			cap *= 2;
		uint8_t *d = realloc(g->data, cap);
		if (!d)
			return -1;
		g->data = d, g->cap = cap;
	}
	memcpy(g->data + g->size, buffer, size);
	g->size += size;
	return (int64_t)size;
}

typedef struct
{
	const uint8_t *data;
	size_t size, at;
} reader_t;

static int64_t CLAP_ABI in_read(const clap_istream_t *s, void *buffer, uint64_t size)
{
	reader_t *r = s->ctx;
	const size_t n = r->size - r->at < size ? r->size - r->at : (size_t)size;
	memcpy(buffer, r->data + r->at, n);
	r->at += n;
	return (int64_t)n;
}

static void put_number(CFMutableDictionaryRef dict, CFStringRef key, SInt32 value)
{
	CFNumberRef n = CFNumberCreate(NULL, kCFNumberSInt32Type, &value);
	CFDictionarySetValue(dict, key, n);
	CFRelease(n);
}

static CFPropertyListRef class_info(au_t *au)
{
	CFMutableDictionaryRef dict = CFDictionaryCreateMutable(NULL, 8, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
	put_number(dict, CFSTR(kAUPresetTypeKey), (SInt32)kAudioUnitType_MusicDevice);
	put_number(dict, CFSTR(kAUPresetSubtypeKey), (SInt32)au->model->subtype);
	put_number(dict, CFSTR(kAUPresetManufacturerKey), (SInt32)MANUFACTURER);
	put_number(dict, CFSTR(kAUPresetVersionKey), (SInt32)VERSION);
	CFStringRef name = CFStringCreateWithCString(NULL, au->preset_name, kCFStringEncodingUTF8);
	CFDictionarySetValue(dict, CFSTR(kAUPresetNameKey), name);
	CFRelease(name);
	grow_t g = { 0 };
	const clap_ostream_t stream = { &g, out_write };
	if (au->state && au->state->save(au->plugin, &stream) && g.size)
	{
		CFDataRef d = CFDataCreate(NULL, g.data, (CFIndex)g.size);
		CFDictionarySetValue(dict, CFSTR("scemu-state"), d);
		CFRelease(d);
	}
	free(g.data);
	return dict;
}

static OSStatus class_info_set(au_t *au, CFPropertyListRef plist)
{
	if (!plist || CFGetTypeID(plist) != CFDictionaryGetTypeID())
		return kAudioUnitErr_InvalidPropertyValue;
	CFDictionaryRef dict = plist;
	CFNumberRef subtype = CFDictionaryGetValue(dict, CFSTR(kAUPresetSubtypeKey));
	SInt32 st = 0;
	if (subtype && CFGetTypeID(subtype) == CFNumberGetTypeID() && CFNumberGetValue(subtype, kCFNumberSInt32Type, &st) &&
	    (OSType)st != au->model->subtype)
		return kAudioUnitErr_InvalidPropertyValue;   /* another model's */
	CFStringRef name = CFDictionaryGetValue(dict, CFSTR(kAUPresetNameKey));
	if (name && CFGetTypeID(name) == CFStringGetTypeID())
		CFStringGetCString(name, au->preset_name, sizeof(au->preset_name), kCFStringEncodingUTF8);
	CFDataRef blob = CFDictionaryGetValue(dict, CFSTR("scemu-state"));
	if (!blob || CFGetTypeID(blob) != CFDataGetTypeID())
		return noErr;                                /* a preset with no machine in it: the name alone */
	if (!au->state)
		return kAudioUnitErr_InvalidPropertyValue;
	reader_t r = { CFDataGetBytePtr(blob), (size_t)CFDataGetLength(blob), 0 };
	const clap_istream_t stream = { &r, in_read };
	__block bool ok = false;
	/* CLAP loads state on the main thread */
	if (pthread_main_np())
		ok = au->state->load(au->plugin, &stream);
	else
		dispatch_sync(dispatch_get_main_queue(), ^{ ok = au->state->load(au->plugin, &stream); });
	return ok ? noErr : kAudioUnitErr_InvalidPropertyValue;
}

/* ---------------------------------------------------------------- properties */

typedef struct
{
	UInt32 size;
	Boolean writable;
} answer_t;

static bool global_only(AudioUnitScope scope, AudioUnitElement element, OSStatus *err)
{
	if (scope != kAudioUnitScope_Global)
		return *err = kAudioUnitErr_InvalidScope, false;
	if (element != 0)
		return *err = kAudioUnitErr_InvalidElement, false;
	return true;
}

static bool view_info(CFURLRef *url, CFStringRef *name);

static OSStatus prop_info(au_t *au, AudioUnitPropertyID id, AudioUnitScope scope, AudioUnitElement element, answer_t *out)
{
	OSStatus err = noErr;
	switch (id)
	{
	case kAudioUnitProperty_ClassInfo:
	case kAudioUnitProperty_ClassInfoFromDocument:
		if (!global_only(scope, element, &err)) return err;
		*out = (answer_t){ sizeof(CFPropertyListRef), true };
		return noErr;
	case kAudioUnitProperty_MaximumFramesPerSlice:
	case kAudioUnitProperty_RenderQuality:
	case kScemuAUProperty_MIDIPort:
		if (!global_only(scope, element, &err)) return err;
		*out = (answer_t){ sizeof(UInt32), true };
		return noErr;
	case kAudioUnitProperty_Latency:
	case kAudioUnitProperty_TailTime:
		if (!global_only(scope, element, &err)) return err;
		*out = (answer_t){ sizeof(Float64), false };
		return noErr;
	case kScemuAUProperty_Status:
		if (!global_only(scope, element, &err)) return err;
		*out = (answer_t){ sizeof(UInt32), false };
		return noErr;
	case kScemuAUProperty_Error:
		if (!global_only(scope, element, &err)) return err;
		*out = (answer_t){ sizeof(CFStringRef), false };
		return noErr;
	case kAudioUnitProperty_PresentPreset:
		if (!global_only(scope, element, &err)) return err;
		*out = (answer_t){ sizeof(AUPreset), true };
		return noErr;
	case kAudioUnitProperty_ElementCount:
		if (element != 0) return kAudioUnitErr_InvalidElement;
		if (scope > kAudioUnitScope_LayerItem) return kAudioUnitErr_InvalidScope;
		*out = (answer_t){ sizeof(UInt32), scope == kAudioUnitScope_Input };
		return noErr;
	case kAudioUnitProperty_SetRenderCallback:
	case kAudioUnitProperty_MakeConnection:
		if (scope != kAudioUnitScope_Input || element != 0) return kAudioUnitErr_InvalidProperty;
		*out = (answer_t){ id == kAudioUnitProperty_MakeConnection ? sizeof(AudioUnitConnection) : sizeof(AURenderCallbackStruct), true };
		return noErr;
	case kAudioUnitProperty_ParameterList:
		if (!global_only(scope, element, &err)) return err;
		*out = (answer_t){ 0, false };
		return noErr;
	case kAudioUnitProperty_StreamFormat:
		if (scope == kAudioUnitScope_Input)
		{
			if (element != 0) return kAudioUnitErr_InvalidElement;
		}
		else if (scope != kAudioUnitScope_Output && scope != kAudioUnitScope_Global)
			return kAudioUnitErr_InvalidScope;
		else if (element != 0)
			return kAudioUnitErr_InvalidElement;
		*out = (answer_t){ sizeof(AudioStreamBasicDescription), true };
		return noErr;
	case kAudioUnitProperty_SampleRate:
		if (scope != kAudioUnitScope_Output && scope != kAudioUnitScope_Global && scope != kAudioUnitScope_Input)
			return kAudioUnitErr_InvalidScope;
		if (element != 0) return kAudioUnitErr_InvalidElement;
		*out = (answer_t){ sizeof(Float64), true };
		return noErr;
	case kAudioUnitProperty_SupportedNumChannels:
		if (!global_only(scope, element, &err)) return err;
		*out = (answer_t){ sizeof(AUChannelInfo), false };
		return noErr;
	case kMusicDeviceProperty_InstrumentName:
	case kAudioUnitProperty_CocoaUI:
		if (!global_only(scope, element, &err)) return err;
		*out = (answer_t){ id == kAudioUnitProperty_CocoaUI ? sizeof(AudioUnitCocoaViewInfo) : sizeof(CFStringRef), false };
		return noErr;
	case kAudioUnitProperty_AudioUnitMIDIProtocol:
		if (!global_only(scope, element, &err)) return err;
		*out = (answer_t){ sizeof(SInt32), false };
		return noErr;
	case kScemuAUProperty_Instance:
		if (!global_only(scope, element, &err)) return err;
		*out = (answer_t){ sizeof(void *), false };
		return noErr;
	default:
		return kAudioUnitErr_InvalidProperty;
	}
}

static OSStatus prop_get(au_t *au, AudioUnitPropertyID id, AudioUnitScope scope, AudioUnitElement element, void *data, UInt32 *size,
                         UInt32 want)
{
	if (*size < want)
		return kAudioUnitErr_InvalidPropertyValue;
	*size = want;
	switch (id)
	{
	case kAudioUnitProperty_ClassInfo:
	case kAudioUnitProperty_ClassInfoFromDocument:
		*(CFPropertyListRef *)data = class_info(au);
		return noErr;
	case kAudioUnitProperty_MaximumFramesPerSlice:
		*(UInt32 *)data = au->max_frames;
		return noErr;
	case kAudioUnitProperty_RenderQuality:
		*(UInt32 *)data = au->render_quality;
		return noErr;
	case kScemuAUProperty_MIDIPort:
		*(UInt32 *)data = atomic_load(&au->midi_port);
		return noErr;
	case kAudioUnitProperty_Latency:
		*(Float64 *)data = 0;
		return noErr;
	case kScemuAUProperty_Status:
		*(UInt32 *)data = au->plugin ? (UInt32)scemu_clap_status(au->plugin) : 2;
		return noErr;
	case kScemuAUProperty_Error:
	{
		/* the caller releases it */
		char text[1200] = "";
		if (au->plugin)
			scemu_clap_error(au->plugin, text, sizeof text);
		else
			snprintf(text, sizeof text, "the plugin could not be made");
		*(CFStringRef *)data = CFStringCreateWithCString(NULL, text, kCFStringEncodingUTF8);
		return noErr;
	}
	case kAudioUnitProperty_TailTime:
		*(Float64 *)data = 4.0;    /* the reverb */
		return noErr;
	case kAudioUnitProperty_PresentPreset:
	{
		AUPreset *p = data;
		p->presetNumber = -1;
		p->presetName = CFStringCreateWithCString(NULL, au->preset_name, kCFStringEncodingUTF8);
		return noErr;
	}
	case kAudioUnitProperty_ElementCount:
		*(UInt32 *)data = scope == kAudioUnitScope_Global || scope == kAudioUnitScope_Output ? 1
		                  : scope == kAudioUnitScope_Input && au->input_bus                ? 1
		                                                                                   : 0;
		return noErr;
	case kAudioUnitProperty_SetRenderCallback:
		*(AURenderCallbackStruct *)data = au->in_cb;
		return noErr;
	case kAudioUnitProperty_MakeConnection:
		*(AudioUnitConnection *)data = au->conn;
		return noErr;
	case kAudioUnitProperty_ParameterList:
		return noErr;
	case kAudioUnitProperty_StreamFormat:
		*(AudioStreamBasicDescription *)data = au->format;
		return noErr;
	case kAudioUnitProperty_SampleRate:
		*(Float64 *)data = au->format.mSampleRate;
		return noErr;
	case kAudioUnitProperty_SupportedNumChannels:
		*(AUChannelInfo *)data = (AUChannelInfo){ 2, 2 };
		return noErr;
	case kMusicDeviceProperty_InstrumentName:
	{
		char name[96];
		snprintf(name, sizeof(name), "%s (sound-carcass)", au->model->title);
		*(CFStringRef *)data = CFStringCreateWithCString(NULL, name, kCFStringEncodingUTF8);
		return noErr;
	}
	case kAudioUnitProperty_CocoaUI:
	{
		AudioUnitCocoaViewInfo *info = data;
		CFURLRef url;
		CFStringRef name;
		if (!view_info(&url, &name))
			return kAudioUnitErr_InvalidPropertyValue;
		info->mCocoaAUViewBundleLocation = url;
		info->mCocoaAUViewClass[0] = name;
		return noErr;
	}
	case kAudioUnitProperty_AudioUnitMIDIProtocol:
		*(SInt32 *)data = kMIDIProtocol_1_0;
		return noErr;
	case kScemuAUProperty_Instance:
		*(void **)data = au;
		return noErr;
	default:
		return kAudioUnitErr_InvalidProperty;
	}
}

static OSStatus prop_set(au_t *au, AudioUnitPropertyID id, AudioUnitScope scope, AudioUnitElement element, const void *data, UInt32 size,
                         UInt32 want)
{
	if (size < want)
		return kAudioUnitErr_InvalidPropertyValue;
	switch (id)
	{
	case kAudioUnitProperty_ClassInfo:
	case kAudioUnitProperty_ClassInfoFromDocument:
		return class_info_set(au, *(const CFPropertyListRef *)data);
	case kAudioUnitProperty_MaximumFramesPerSlice:
		if (au->initialized)
			return kAudioUnitErr_Initialized;
		au->max_frames = *(const UInt32 *)data;
		notify_all(au, id, scope, element);
		return noErr;
	case kAudioUnitProperty_RenderQuality:
		au->render_quality = *(const UInt32 *)data;
		return noErr;
	case kScemuAUProperty_MIDIPort:
		atomic_store(&au->midi_port, *(const UInt32 *)data);
		return noErr;
	case kAudioUnitProperty_PresentPreset:
	{
		const AUPreset *p = data;
		if (p->presetName)
			CFStringGetCString(p->presetName, au->preset_name, sizeof(au->preset_name), kCFStringEncodingUTF8);
		return noErr;
	}
	case kAudioUnitProperty_ElementCount:
	{
		if (scope != kAudioUnitScope_Input) return kAudioUnitErr_InvalidScope;
		const UInt32 n = *(const UInt32 *)data;
		if (n > 1) return kAudioUnitErr_InvalidPropertyValue;
		if ((n != 0) != au->input_bus)
		{
			au->input_bus = n != 0;
			if (!au->input_bus)
				au->in_cb = (AURenderCallbackStruct){ 0 }, au->conn = (AudioUnitConnection){ 0 };
			notify_all(au, id, scope, element);
		}
		return noErr;
	}
	case kAudioUnitProperty_SetRenderCallback:
		au->in_cb = *(const AURenderCallbackStruct *)data;
		return noErr;
	case kAudioUnitProperty_MakeConnection:
		au->conn = *(const AudioUnitConnection *)data;
		return noErr;
	case kAudioUnitProperty_StreamFormat:
	{
		const AudioStreamBasicDescription *f = data;
		if (f->mFormatID != kAudioFormatLinearPCM || !(f->mFormatFlags & kAudioFormatFlagIsFloat) || f->mBitsPerChannel != 32 ||
		    f->mChannelsPerFrame < 1 || f->mChannelsPerFrame > 2 || !(f->mSampleRate > 0))
			return kAudioUnitErr_FormatNotSupported;
		if (scope == kAudioUnitScope_Input)
		{
			if (f->mSampleRate != au->format.mSampleRate) return kAudioUnitErr_FormatNotSupported;
			notify_all(au, id, scope, element);
			return noErr;
		}
		if (au->initialized && f->mSampleRate != au->format.mSampleRate)
			return kAudioUnitErr_Initialized;
		au->format = *f;
		notify_all(au, id, scope, element);
		return noErr;
	}
	case kAudioUnitProperty_SampleRate:
	{
		const Float64 rate = *(const Float64 *)data;
		if (!(rate > 0)) return kAudioUnitErr_InvalidPropertyValue;
		if (au->initialized && rate != au->format.mSampleRate) return kAudioUnitErr_Initialized;
		au->format.mSampleRate = rate;
		notify_all(au, kAudioUnitProperty_SampleRate, scope, element);
		notify_all(au, kAudioUnitProperty_StreamFormat, scope, element);
		return noErr;
	}
	default:
		return kAudioUnitErr_InvalidProperty;
	}
}

/* ---------------------------------------------------------------- the entry points */

static OSStatus au_open(void *self, AudioComponentInstance instance)
{
	au_t *au = self;
	au->instance = instance;
	char id[128];
	snprintf(id, sizeof(id), ID_PREFIX "%s", au->model->name);
	const clap_plugin_factory_t *f = clap_entry.get_factory(CLAP_PLUGIN_FACTORY_ID);
	au->plugin = f ? f->create_plugin(f, &au->host, id) : NULL;
	if (!au->plugin || !au->plugin->init(au->plugin))
	{
		os_log_error(au_log(), "%{public}s: the CLAP plugin %{public}s did not start", au->model->title, id);
		if (au->plugin)
			au->plugin->destroy(au->plugin);
		au->plugin = NULL;
		return kAudioUnitErr_FailedInitialization;
	}
	au->audio_ports = au->plugin->get_extension(au->plugin, CLAP_EXT_AUDIO_PORTS);
	au->gui = au->plugin->get_extension(au->plugin, CLAP_EXT_GUI);
	au->state = au->plugin->get_extension(au->plugin, CLAP_EXT_STATE);
	au->timer_support = au->plugin->get_extension(au->plugin, CLAP_EXT_TIMER_SUPPORT);
	if (au->audio_ports)
	{
		au->out_ports = au->audio_ports->count(au->plugin, false);
		au->in_ports = au->audio_ports->count(au->plugin, true);
		for (uint32_t i = 0; i < au->out_ports && i < MAX_PORTS; i++)
		{
			clap_audio_port_info_t info;
			au->out_ch[i] = au->audio_ports->get(au->plugin, i, false, &info) && info.channel_count <= MAX_CH ? info.channel_count : MAX_CH;
		}
		for (uint32_t i = 0; i < au->in_ports && i < MAX_PORTS; i++)
		{
			clap_audio_port_info_t info;
			au->in_ch[i] = au->audio_ports->get(au->plugin, i, true, &info) && info.channel_count <= MAX_CH ? info.channel_count : MAX_CH;
		}
	}
	if (au->out_ports > MAX_PORTS) au->out_ports = MAX_PORTS;
	if (au->in_ports > MAX_PORTS) au->in_ports = MAX_PORTS;
	return noErr;
}

static OSStatus au_close(void *self)
{
	au_t *au = self;
	atomic_store(&au->closed, true);
	void (^close)(void) = ^{
		if (au->view)
			au->view->au = NULL;
		au->view = nil;
		if (au->plugin)
		{
			if (au->gui)
				au->gui->destroy(au->plugin);
			plugin_deactivate(au);
			au->plugin->destroy(au->plugin);
			au->plugin = NULL;
		}
		for (int i = 0; i < TIMERS; i++)
		{
			[au->timers[i] invalidate];
			au->timers[i] = nil;
		}
	};
	if (pthread_main_np())
		close();
	else
		dispatch_sync(dispatch_get_main_queue(), close);
	au_release(au);
	return noErr;
}

static OSStatus au_initialize(void *self)
{
	au_t *au = self;
	if (au->initialized)
		return noErr;
	__block bool ok = false;
	if (pthread_main_np())
		ok = plugin_activate(au);
	else
		dispatch_sync(dispatch_get_main_queue(), ^{ ok = plugin_activate(au); });
	if (!ok)
		return kAudioUnitErr_FailedInitialization;
	au->initialized = true;
	return noErr;
}

static OSStatus au_uninitialize(void *self)
{
	au_t *au = self;
	au->initialized = false;
	if (pthread_main_np())
		plugin_deactivate(au);
	else
		dispatch_sync(dispatch_get_main_queue(), ^{ plugin_deactivate(au); });
	return noErr;
}

static OSStatus au_get_property_info(void *self, AudioUnitPropertyID id, AudioUnitScope scope, AudioUnitElement element, UInt32 *size,
                                     Boolean *writable)
{
	answer_t a;
	const OSStatus st = prop_info(self, id, scope, element, &a);
	if (st != noErr)
		return st;
	if (size)
		*size = a.size;
	if (writable)
		*writable = a.writable;
	return noErr;
}

static OSStatus au_get_property(void *self, AudioUnitPropertyID id, AudioUnitScope scope, AudioUnitElement element, void *data,
                                UInt32 *size)
{
	if (!data || !size)
		return kAudio_ParamError;
	answer_t a;
	const OSStatus st = prop_info(self, id, scope, element, &a);
	return st != noErr ? st : prop_get(self, id, scope, element, data, size, a.size);
}

static OSStatus au_set_property(void *self, AudioUnitPropertyID id, AudioUnitScope scope, AudioUnitElement element, const void *data,
                                UInt32 size)
{
	if (!data)
		return kAudio_ParamError;
	answer_t a;
	const OSStatus st = prop_info(self, id, scope, element, &a);
	if (st != noErr)
		return st;
	if (!a.writable)
		return kAudioUnitErr_PropertyNotWritable;
	return prop_set(self, id, scope, element, data, size, a.size);
}

static OSStatus au_add_property_listener(void *self, AudioUnitPropertyID id, AudioUnitPropertyListenerProc proc, void *ref)
{
	au_t *au = self;
	if (!proc)
		return kAudio_ParamError;
	if (au->listener_count == LISTENERS)
		return kAudio_MemFullError;
	au->listeners[au->listener_count].id = id;
	au->listeners[au->listener_count].proc = proc;
	au->listeners[au->listener_count++].ref = ref;
	return noErr;
}

static OSStatus remove_listener(au_t *au, AudioUnitPropertyID id, AudioUnitPropertyListenerProc proc, void *ref, bool any_ref)
{
	for (int i = 0; i < au->listener_count;)
		if (au->listeners[i].id == id && au->listeners[i].proc == proc && (any_ref || au->listeners[i].ref == ref))
			au->listeners[i] = au->listeners[--au->listener_count];
		else
			i++;
	return noErr;
}

static OSStatus au_remove_property_listener(void *self, AudioUnitPropertyID id, AudioUnitPropertyListenerProc proc)
{
	return remove_listener(self, id, proc, NULL, true);
}

static OSStatus au_remove_property_listener_ud(void *self, AudioUnitPropertyID id, AudioUnitPropertyListenerProc proc, void *ref)
{
	return remove_listener(self, id, proc, ref, false);
}

static OSStatus au_add_render_notify(void *self, AURenderCallback proc, void *ref)
{
	au_t *au = self;
	if (!proc)
		return kAudio_ParamError;
	if (au->notify_count == NOTIFIES)
		return kAudio_MemFullError;
	au->notifies[au->notify_count].proc = proc;
	au->notifies[au->notify_count++].ref = ref;
	return noErr;
}

static OSStatus au_remove_render_notify(void *self, AURenderCallback proc, void *ref)
{
	au_t *au = self;
	for (int i = 0; i < au->notify_count;)
		if (au->notifies[i].proc == proc && au->notifies[i].ref == ref)
			au->notifies[i] = au->notifies[--au->notify_count];
		else
			i++;
	return noErr;
}

static OSStatus au_get_parameter(void *self, AudioUnitParameterID id, AudioUnitScope scope, AudioUnitElement element,
                                 AudioUnitParameterValue *value)
{
	return kAudioUnitErr_InvalidParameter;
}

static OSStatus au_set_parameter(void *self, AudioUnitParameterID id, AudioUnitScope scope, AudioUnitElement element,
                                 AudioUnitParameterValue value, UInt32 offset)
{
	return kAudioUnitErr_InvalidParameter;
}

static OSStatus au_schedule_parameters(void *self, const AudioUnitParameterEvent *events, UInt32 count) { return noErr; }

static OSStatus au_reset(void *self, AudioUnitScope scope, AudioUnitElement element)
{
	au_t *au = self;
	if (au->plugin && au->activated)
		au->plugin->reset(au->plugin);
	return noErr;
}

static uint32_t short_length(uint8_t status)
{
	switch (status & 0xf0)
	{
	case 0xc0:
	case 0xd0: return 2;
	case 0xf0: return status == 0xf1 || status == 0xf3 ? 2 : status == 0xf2 ? 3 : 1;
	default: return 3;
	}
}

static OSStatus au_midi_event(void *self, UInt32 status, UInt32 d1, UInt32 d2, UInt32 offset)
{
	au_t *au = self;
	const uint8_t b[3] = { (uint8_t)status, (uint8_t)(d1 & 0x7f), (uint8_t)(d2 & 0x7f) };
	midi_queue(au, offset, (uint16_t)atomic_load(&au->midi_port), b, short_length(b[0]));
	return noErr;
}

static OSStatus au_sysex(void *self, const UInt8 *data, UInt32 length)
{
	au_t *au = self;
	if (!data || !length)
		return kAudio_ParamError;
	midi_queue(au, 0, (uint16_t)atomic_load(&au->midi_port), data, length);
	return noErr;
}

/* a MIDI 1.0 event list: a UMP's group other than 0 is its port, group 0 the property's */
static OSStatus au_midi_event_list(void *self, UInt32 offset, const MIDIEventList *list)
{
	au_t *au = self;
	if (!list)
		return kAudio_ParamError;
	if (trace())
		fprintf(stderr, "[scemu au %s] an event list, protocol %d, %u packets\n", au->model->name, (int)list->protocol, list->numPackets);
	const uint16_t port = (uint16_t)atomic_load(&au->midi_port);
	uint8_t (*sysex)[16384] = au->sysex;
	size_t *sysex_len = au->sysex_len;
	const MIDIEventPacket *p = &list->packet[0];
	for (UInt32 n = 0; n < list->numPackets; n++, p = MIDIEventPacketNext(p))
	{
		const UInt32 at = p->timeStamp < au->max_frames ? (UInt32)p->timeStamp : offset;
		for (UInt32 w = 0; w < p->wordCount;)
		{
			const UInt32 word = p->words[w];
			const unsigned type = word >> 28, group = (word >> 24) & 15;
			if (type == 2)          /* MIDI 1.0 channel voice */
			{
				const uint8_t b[3] = { (uint8_t)(word >> 16), (uint8_t)(word >> 8) & 0x7f, (uint8_t)word & 0x7f };
				midi_queue(au, at, group ? group : port, b, short_length(b[0]));
				w += 1;
			}
			else if (type == 1)     /* system common and real time */
			{
				const uint8_t b[3] = { (uint8_t)(word >> 16), (uint8_t)(word >> 8) & 0x7f, (uint8_t)word & 0x7f };
				midi_queue(au, at, group ? group : port, b, short_length(b[0]));
				w += 1;
			}
			else if (type == 3 && w + 1 < p->wordCount)   /* sysex7, six bytes a packet at most */
			{
				const unsigned status = (word >> 20) & 15, count = (word >> 16) & 15;
				const uint8_t bytes[6] = { (uint8_t)(word >> 8), (uint8_t)word, (uint8_t)(p->words[w + 1] >> 24),
				                           (uint8_t)(p->words[w + 1] >> 16), (uint8_t)(p->words[w + 1] >> 8), (uint8_t)p->words[w + 1] };
				const unsigned g = group < MAX_PORTS ? group : 0;
				if (status == 0 || status == 1)   /* complete, or a start */
				{
					sysex[g][0] = 0xf0;
					sysex_len[g] = 1;
				}
				for (unsigned i = 0; i < count && i < 6 && sysex_len[g] < sizeof(sysex[g]) - 1; i++)
					sysex[g][sysex_len[g]++] = bytes[i] & 0x7f;
				if ((status == 0 || status == 3) && sysex_len[g])   /* complete, or an end */
				{
					sysex[g][sysex_len[g]++] = 0xf7;
					midi_queue(au, at, group ? group : port, sysex[g], (uint32_t)sysex_len[g]);
					sysex_len[g] = 0;
				}
				w += 2;
			}
			else
				w += type >= 3 && type <= 4 ? 2 : type == 5 || type >= 13 ? 4 : 1;   /* what MIDI 1.0 has no use for */
		}
	}
	return noErr;
}

static OSStatus au_start_note(void *self, MusicDeviceInstrumentID inst, MusicDeviceGroupID group, NoteInstanceID *id, UInt32 offset,
                              const MusicDeviceNoteParams *params)
{
	au_t *au = self;
	if (id)
		*id = 0;
	if (!params || params->argCount < 2)
		return kAudio_ParamError;
	const uint8_t b[3] = { (uint8_t)(0x90 | (group & 15)), (uint8_t)((int)lround(params->mPitch) & 0x7f),
	                       (uint8_t)((int)lround(params->mVelocity) & 0x7f) };
	midi_queue(au, offset, (uint16_t)atomic_load(&au->midi_port), b, 3);
	return noErr;
}

static OSStatus au_stop_note(void *self, MusicDeviceGroupID group, NoteInstanceID id, UInt32 offset)
{
	au_t *au = self;
	const uint8_t b[3] = { (uint8_t)(0xb0 | (group & 15)), 123, 0 };
	midi_queue(au, offset, (uint16_t)atomic_load(&au->midi_port), b, 3);
	return noErr;
}

static OSStatus au_prepare_instrument(void *self, MusicDeviceInstrumentID inst, MusicDeviceGroupID group, UInt32 offset) { return noErr; }
static OSStatus au_release_instrument(void *self, MusicDeviceInstrumentID inst, MusicDeviceGroupID group, UInt32 offset) { return noErr; }

static AudioComponentMethod au_lookup(SInt16 selector)
{
	switch (selector)
	{
	case kAudioUnitInitializeSelect: return (AudioComponentMethod)au_initialize;
	case kAudioUnitUninitializeSelect: return (AudioComponentMethod)au_uninitialize;
	case kAudioUnitGetPropertyInfoSelect: return (AudioComponentMethod)au_get_property_info;
	case kAudioUnitGetPropertySelect: return (AudioComponentMethod)au_get_property;
	case kAudioUnitSetPropertySelect: return (AudioComponentMethod)au_set_property;
	case kAudioUnitAddPropertyListenerSelect: return (AudioComponentMethod)au_add_property_listener;
	case kAudioUnitRemovePropertyListenerSelect: return (AudioComponentMethod)au_remove_property_listener;
	case kAudioUnitRemovePropertyListenerWithUserDataSelect: return (AudioComponentMethod)au_remove_property_listener_ud;
	case kAudioUnitAddRenderNotifySelect: return (AudioComponentMethod)au_add_render_notify;
	case kAudioUnitRemoveRenderNotifySelect: return (AudioComponentMethod)au_remove_render_notify;
	case kAudioUnitGetParameterSelect: return (AudioComponentMethod)au_get_parameter;
	case kAudioUnitSetParameterSelect: return (AudioComponentMethod)au_set_parameter;
	case kAudioUnitScheduleParametersSelect: return (AudioComponentMethod)au_schedule_parameters;
	case kAudioUnitRenderSelect: return (AudioComponentMethod)au_render;
	case kAudioUnitResetSelect: return (AudioComponentMethod)au_reset;
	case kMusicDeviceMIDIEventSelect: return (AudioComponentMethod)au_midi_event;
	case kMusicDeviceSysExSelect: return (AudioComponentMethod)au_sysex;
	case kMusicDeviceMIDIEventListSelect: return (AudioComponentMethod)au_midi_event_list;
	case kMusicDeviceStartNoteSelect: return (AudioComponentMethod)au_start_note;
	case kMusicDeviceStopNoteSelect: return (AudioComponentMethod)au_stop_note;
	case kMusicDevicePrepareInstrumentSelect: return (AudioComponentMethod)au_prepare_instrument;
	case kMusicDeviceReleaseInstrumentSelect: return (AudioComponentMethod)au_release_instrument;
	default: return NULL;
	}
}

/* ---------------------------------------------------------------- the factory */

static const model_t *model_of(OSType subtype)
{
	for (size_t i = 0; i < MODEL_COUNT; i++)
		if (MODELS[i].subtype == subtype)
			return &MODELS[i];
	return NULL;
}

/* the CLAP entry, once for the process: the path is the component's own */
static bool entry_ready(void)
{
	static bool ok;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		Dl_info info;
		ok = clap_entry.init(dladdr((const void *)entry_ready, &info) && info.dli_fname ? info.dli_fname : "");
	});
	return ok;
}

__attribute__((visibility("default"))) AudioComponentPlugInInterface *ScemuAUFactory(const AudioComponentDescription *desc)
{
	if (!desc || desc->componentType != kAudioUnitType_MusicDevice)
		return NULL;
	const model_t *model = model_of(desc->componentSubType);
	if (!model || !entry_ready())
		return NULL;
	au_t *au = calloc(1, sizeof(*au));
	if (!au)
		return NULL;
	au->in = calloc(1, sizeof(midi_queue_t));
	au->work = calloc(1, sizeof(midi_queue_t));
	au->ev_midi = calloc(MIDI_EVENTS, sizeof(*au->ev_midi));
	au->ev_sysex = calloc(MIDI_EVENTS, sizeof(*au->ev_sysex));
	au->ev_list = calloc(MIDI_EVENTS, sizeof(*au->ev_list));
	if (!au->in || !au->work || !au->ev_midi || !au->ev_sysex || !au->ev_list)
	{
		free(au->in), free(au->work), free(au->ev_midi), free(au->ev_sysex), free(au->ev_list), free(au);
		return NULL;
	}
	atomic_init(&au->refs, 1);
	pthread_mutex_init(&au->midi_lock, NULL);
	au->model = model;
	au->format = default_format();
	au->max_frames = MAX_FRAMES_DEFAULT;
	snprintf(au->preset_name, sizeof(au->preset_name), "%s", model->title);
	au->host = (clap_host_t){ CLAP_VERSION_INIT, au, "sound-carcass AU", "sound-carcass", "", "0.1.0",
	                          h_extension, h_request_restart, h_request_process, h_request_callback };
	au->iface.Open = au_open;
	au->iface.Close = au_close;
	au->iface.Lookup = au_lookup;
	au->iface.reserved = NULL;
	return &au->iface;
}

/* the models this binary serves, for a host that registers them itself (as XGMidi JamStation does): the count,
   and each one's subtype, CLAP name ("sc8850") and title ("SC-8850") */
__attribute__((visibility("default"))) unsigned ScemuAUModelCount(void) { return (unsigned)MODEL_COUNT; }

__attribute__((visibility("default"))) bool ScemuAUModel(unsigned index, OSType *subtype, const char **name, const char **title)
{
	if (index >= MODEL_COUNT)
		return false;
	if (subtype) *subtype = MODELS[index].subtype;
	if (name) *name = MODELS[index].name;
	if (title) *title = MODELS[index].title;
	return true;
}

__attribute__((visibility("default"))) OSType ScemuAUManufacturer(void) { return MANUFACTURER; }

/* Whether the model's ROM set is where a unit of it would look (SCEMU_ROMS, the settings), found by content, without
   making a unit: for a host's list of the models (JamStation marks those it can play).  What it lacks in `text`. */
__attribute__((visibility("default"))) bool ScemuAUROMsFound(OSType subtype, char *text, size_t size)
{
	const model_t *model = model_of(subtype);
	char none[1];
	if (!text || !size)
		text = none, size = sizeof none;
	text[0] = 0;
	if (!model)
		return false;
	char err[512] = "", dir[1024];
	scgui_settings_t s;
	scgui_settings_load(&s, err, sizeof err);
	scgui_settings_romdir(&s, model->name, dir, sizeof dir);
	scgui_rom_file_t files[SCGUI_ROLES];
	scemu_rom_path_t paths[SCGUI_ROLES];
	const int count = scgui_rom_paths(&s, NULL, model->name, paths, files, SCGUI_ROLES);
	return scemu_files_status(model->name, dir, paths, count, text, size);
}

/* ---------------------------------------------------------------- the window */

static NSString *const VIEW_FACTORY = @"ScemuAUViewFactory";

static bool view_info(CFURLRef *url, CFStringRef *name)
{
	Class cls = NSClassFromString(VIEW_FACTORY);
	NSURL *where = cls ? [[NSBundle bundleForClass:cls] bundleURL] : nil;
	if (!where)
		return false;
	*url = (CFURLRef)CFRetain((__bridge CFTypeRef)where);
	*name = CFStringCreateCopy(NULL, (__bridge CFStringRef)VIEW_FACTORY);
	return true;
}

/* the CLAP plugin's window, made once the view is in a window and let go when it leaves it */
@implementation ScemuAUView

- (BOOL)isFlipped { return YES; }

- (void)open
{
	if (opened || !au || !au->gui || !self.window)
		return;
	if (!au->gui->create(au->plugin, CLAP_WINDOW_API_COCOA, false))
		return;
	opened = true;
	const clap_window_t w = { CLAP_WINDOW_API_COCOA, { .cocoa = (__bridge void *)self } };
	uint32_t width = (uint32_t)self.frame.size.width, height = (uint32_t)self.frame.size.height;
	au->gui->adjust_size(au->plugin, &width, &height);
	au->gui->set_size(au->plugin, width, height);
	au->gui->set_parent(au->plugin, &w);
	au->gui->show(au->plugin);
}

- (void)close
{
	if (!opened)
		return;
	opened = false;
	if (au && au->gui)
		au->gui->destroy(au->plugin);
}

- (void)viewDidMoveToWindow
{
	[super viewDidMoveToWindow];
	if (self.window)
		[self open];
	else
		[self close];
}

- (void)setFrameSize:(NSSize)size
{
	[super setFrameSize:size];
	if (opened && au && au->gui)
	{
		uint32_t width = (uint32_t)size.width, height = (uint32_t)size.height;
		au->gui->adjust_size(au->plugin, &width, &height);
		au->gui->set_size(au->plugin, width, height);
	}
}

- (void)dealloc
{
	[self close];
	if (au)
	{
		if (au->view == self)
			au->view = nil;
		au_release(au);
	}
	[super dealloc];
}

@end

@interface ScemuAUViewFactory : NSObject <AUCocoaUIBase>
@end

@implementation ScemuAUViewFactory

- (unsigned)interfaceVersion { return 0; }

- (NSView *)uiViewForAudioUnit:(AudioUnit)unit withSize:(NSSize)preferred
{
	au_t *au = NULL;
	UInt32 size = sizeof(au);
	if (AudioUnitGetProperty(unit, kScemuAUProperty_Instance, kAudioUnitScope_Global, 0, &au, &size) != noErr || !au || !au->gui)
		return nil;
	if (au->view)
		return nil;   /* one window a unit, as the CLAP plugin has */
	/* the size the plugin asks for: its own, before its window is made */
	uint32_t width = 1280, height = 800;
	if (au->gui->create(au->plugin, CLAP_WINDOW_API_COCOA, false))
	{
		au->gui->get_size(au->plugin, &width, &height);
		au->gui->destroy(au->plugin);
	}
	ScemuAUView *view = [[ScemuAUView alloc] initWithFrame:NSMakeRect(0, 0, width, height)];
	au_retain(au);
	view->au = au;
	au->view = view;
	return [view autorelease];
}

- (NSString *)description { return @"sound-carcass"; }

@end
