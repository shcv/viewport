/* Turns compressed video and sound into pictures and samples, for the player in
 * terminal/player.zig. Files are a stranger's, so before this gets any of it it
 * locks itself in: it has two pipes and memory, and that is all. It knows no
 * files, no clock and no device, and never decides anything.
 *
 * Messages are like those of vp-module: length (4 bytes), kind (1), number (4),
 * contents; little-endian. The number is that of the track.
 *
 *   to it    1 OPEN     struct opening, then what the codec needs to know
 *            2 DATA     time (8 bytes), then one compressed picture or piece of sound
 *            3 END      give out all that is left
 *            4 RESTART  forget all of this track. What follows is from elsewhere
 *   from it  1 OPENED   why not, or nothing
 *            2 PICTURE  time (8), width (4), height (4), then red, green, blue and 255
 *            3 SOUND    time (8), then pairs of 32-bit floats, 48000 a second
 *            4 DONE     this DATA, END or RESTART was dealt with: its kind
 */
#define _GNU_SOURCE
#include <errno.h>
#include <linux/audit.h>
#include <linux/filter.h>
#include <linux/seccomp.h>
#include <sched.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/prctl.h>
#include <sys/resource.h>
#include <sys/syscall.h>
#include <unistd.h>

#include <libavcodec/avcodec.h>
#include <libavutil/channel_layout.h>
#include <libavutil/imgutils.h>
#include <libavutil/opt.h>
#include <libswresample/swresample.h>
#include <libswscale/swscale.h>

enum { OPEN = 1, DATA, END, RESTART };
enum { OPENED = 1, PICTURE, SOUND, DONE };
enum { TRACKS = 4, RATE = 48000, MOST = 64 << 20, SIDE = 8192 };

struct opening {
    char codec[16]; /* A name of FFmpeg's, ended by zeros. */
    uint32_t width, height, rate, channels;
    /* Pictures are made smaller until they fit into this. */
    uint32_t most_width, most_height;
};

static struct track {
    AVCodecContext *codec;
    struct opening is;
    struct SwsContext *scale;
    struct SwrContext *sound;
    int from[5], sound_from[3];
} tracks[TRACKS];

static const char *const codecs[] = {"h264", "hevc", "av1", "vp9", "vp8", "aac", "opus", "vorbis", "mp3", "flac", 0};

static void leave(void) { _exit(0); }

static void take(void *to, size_t n) {
    for (char *p = to; n > 0;) {
        ssize_t got = read(0, p, n);
        if (got < 0 && errno == EINTR) continue;
        if (got <= 0) leave();
        p += got, n -= (size_t)got;
    }
}

static void give(const void *from, size_t n) {
    for (const char *p = from; n > 0;) {
        ssize_t put = write(1, p, n);
        if (put < 0 && errno == EINTR) continue;
        if (put <= 0) leave();
        p += put, n -= (size_t)put;
    }
}

static void head(uint32_t length, uint8_t kind, uint32_t number) {
    uint8_t h[9];
    memcpy(h, &length, 4), h[4] = kind, memcpy(h + 5, &number, 4);
    give(h, sizeof h);
}

static void say(uint8_t kind, uint32_t number, const char *text) {
    head((uint32_t)strlen(text), kind, number);
    give(text, strlen(text));
}

/* ── The lock ───────────────────────────────────────────────────────── */

#define ALLOW(name) BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, SYS_##name, 0, 1), BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW)
#define REFUSE(name, why) BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, SYS_##name, 0, 1), BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | (why))
#define ARGUMENT(n) BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, args) + 8 * (n))
/* Memory, but never any that can be run. */
#define NO_CODE(name) \
    BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, SYS_##name, 0, 4), ARGUMENT(2), \
        BPF_JUMP(BPF_JMP | BPF_JSET | BPF_K, PROT_EXEC, 1, 0), BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW), \
        BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_KILL_PROCESS)

static int lock(void) {
#if defined __x86_64__
    const uint32_t arch = AUDIT_ARCH_X86_64;
#elif defined __aarch64__
    const uint32_t arch = AUDIT_ARCH_AARCH64;
#endif
    struct sock_filter code[] = {
        BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, arch)),
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, arch, 1, 0),
        BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_KILL_PROCESS),
        BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, nr)),
        ALLOW(read), ALLOW(write), ALLOW(futex), ALLOW(munmap), ALLOW(mremap), ALLOW(madvise), ALLOW(brk), ALLOW(close),
        ALLOW(clock_gettime), ALLOW(clock_nanosleep), ALLOW(getrandom), ALLOW(sched_yield), ALLOW(getpid), ALLOW(gettid),
        ALLOW(rt_sigreturn), ALLOW(rt_sigprocmask), ALLOW(rt_sigaction), ALLOW(restart_syscall), ALLOW(exit), ALLOW(exit_group),
        /* Threads of its own, but no other process. The newer call cannot be
         * looked into, so the C library has to use the older one. */
        ALLOW(set_robust_list), ALLOW(rseq), REFUSE(clone3, ENOSYS),
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, SYS_clone, 0, 4), ARGUMENT(0),
        BPF_JUMP(BPF_JMP | BPF_JSET | BPF_K, CLONE_THREAD, 0, 1), BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW),
        BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_KILL_PROCESS),
        /* The C library and FFmpeg try these, and do without. */
        REFUSE(openat, EACCES), REFUSE(sched_getaffinity, EACCES), REFUSE(prctl, EPERM),
        NO_CODE(mmap), NO_CODE(mprotect),
        BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_KILL_PROCESS),
    };
    struct sock_fprog program = {sizeof code / sizeof *code, code};
    struct rlimit none = {0, 0}, memory = {(rlim_t)4 << 30, (rlim_t)4 << 30};
    return setrlimit(RLIMIT_CORE, &none) || setrlimit(RLIMIT_AS, &memory) || prctl(PR_SET_DUMPABLE, 0, 0, 0, 0)
        || prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) || prctl(PR_SET_SECCOMP, SECCOMP_MODE_FILTER, &program, 0, 0);
}

/* ── The work ───────────────────────────────────────────────────────── */

static void drop(struct track *t) {
    avcodec_free_context(&t->codec);
    sws_freeContext(t->scale);
    swr_free(&t->sound);
    memset(t, 0, sizeof *t);
}

static const char *start(struct track *t, const uint8_t *data, size_t size, int threads) {
    drop(t);
    if (size < sizeof t->is) return "failed";
    memcpy(&t->is, data, sizeof t->is);
    data += sizeof t->is, size -= sizeof t->is;
    int known = 0;
    for (int i = 0; codecs[i]; i++) known |= !strncmp(codecs[i], t->is.codec, sizeof t->is.codec);
    const AVCodec *codec = known ? avcodec_find_decoder_by_name(t->is.codec) : 0;
    if (known && !codec) codec = avcodec_find_decoder(avcodec_descriptor_get_by_name(t->is.codec)->id);
    if (!codec) return "unsupported";
    AVCodecContext *c = t->codec = avcodec_alloc_context3(codec);
    if (!c) return "failed";
    if (size > 0) {
        c->extradata = av_mallocz(size + AV_INPUT_BUFFER_PADDING_SIZE);
        if (!c->extradata) return "failed";
        memcpy(c->extradata, data, size);
        c->extradata_size = (int)size;
    }
    c->pkt_timebase = (AVRational){1, 1000000};
    c->max_pixels = (int64_t)SIDE * SIDE;
    if (codec->type == AVMEDIA_TYPE_VIDEO) {
        c->width = (int)t->is.width, c->height = (int)t->is.height;
        c->thread_count = threads;
    } else {
        c->sample_rate = (int)t->is.rate;
        if (t->is.channels > 0 && t->is.channels <= 8) av_channel_layout_default(&c->ch_layout, (int)t->is.channels);
    }
    return avcodec_open2(c, codec, 0) < 0 ? "unsupported" : "";
}

static void picture(struct track *t, uint32_t number, const AVFrame *f) {
    if (f->width <= 0 || f->height <= 0 || f->width > SIDE || f->height > SIDE) return;
    /* Pixels need not be square. They are on the screen. */
    int64_t w = f->width, h = f->height;
    AVRational shape = f->sample_aspect_ratio;
    if (shape.num > 0 && shape.den > 0 && shape.num < 100 * (int64_t)shape.den && shape.den < 100 * (int64_t)shape.num)
        w = av_rescale(w, shape.num, shape.den);
    int64_t mw = t->is.most_width, mh = t->is.most_height;
    if (w > mw) h = av_rescale(h, mw, w), w = mw;
    if (h > mh) w = av_rescale(w, mh, h), h = mh;
    if (w < 1) w = 1;
    if (h < 1) h = 1;
    int full = f->color_range == AVCOL_RANGE_JPEG;
    int space = f->colorspace == AVCOL_SPC_UNSPECIFIED ? (f->height >= 720 ? AVCOL_SPC_BT709 : AVCOL_SPC_SMPTE170M) : f->colorspace;
    int from[5] = {f->width, f->height, f->format, full, space};
    if (!t->scale || memcmp(from, t->from, sizeof from)) {
        sws_freeContext(t->scale);
        int same = w == f->width && h == f->height;
        t->scale = sws_getContext(f->width, f->height, f->format, (int)w, (int)h, AV_PIX_FMT_RGB0, same ? SWS_POINT : SWS_BILINEAR, 0, 0, 0);
        memcpy(t->from, from, sizeof from);
        if (t->scale) sws_setColorspaceDetails(t->scale, sws_getCoefficients(space), full, sws_getCoefficients(SWS_CS_DEFAULT), 1, 0, 1 << 16, 1 << 16);
    }
    static uint8_t *pixels;
    static size_t room;
    size_t size = (size_t)w * (size_t)h * 4;
    if (room < size) {
        free(pixels);
        pixels = aligned_alloc(64, (size + 127) & ~(size_t)63);
        room = pixels ? size : 0;
    }
    if (!t->scale || !pixels) return;
    uint8_t *to[4] = {pixels};
    int row[4] = {(int)w * 4};
    if (sws_scale(t->scale, (const uint8_t *const *)f->data, f->linesize, 0, f->height, to, row) != h) return;
    /* The fourth byte is left to chance by some ways of doing it. */
    uint32_t *all = (uint32_t *)pixels;
    for (size_t i = 0; i < size / 4; i++) all[i] |= 0xff000000u;
    int64_t time = f->best_effort_timestamp;
    uint32_t is[2] = {(uint32_t)w, (uint32_t)h};
    head((uint32_t)size + 16, PICTURE, number);
    give(&time, 8), give(is, 8), give(pixels, size);
}

static void samples(struct track *t, uint32_t number, const AVFrame *f) {
    static float *all;
    static int room;
    int from[3] = {f->sample_rate, f->format, f->ch_layout.nb_channels};
    if (f->sample_rate <= 0 || f->nb_samples <= 0) return;
    if (!t->sound || memcmp(from, t->sound_from, sizeof from)) {
        AVChannelLayout two = AV_CHANNEL_LAYOUT_STEREO;
        swr_free(&t->sound);
        if (swr_alloc_set_opts2(&t->sound, &two, AV_SAMPLE_FMT_FLT, RATE, &f->ch_layout, f->format, f->sample_rate, 0, 0) < 0 || swr_init(t->sound) < 0) {
            swr_free(&t->sound);
            return;
        }
        memcpy(t->sound_from, from, sizeof from);
    }
    int64_t before = swr_get_delay(t->sound, 1000000);
    int most = swr_get_out_samples(t->sound, f->nb_samples);
    if (most > room) {
        free(all);
        all = malloc((size_t)most * 8);
        room = all ? most : 0;
    }
    if (!all) return;
    uint8_t *to = (uint8_t *)all;
    int n = swr_convert(t->sound, &to, most, (const uint8_t **)f->extended_data, f->nb_samples);
    if (n <= 0) return;
    int64_t time = f->best_effort_timestamp;
    if (time != AV_NOPTS_VALUE) time -= before;
    head((uint32_t)n * 8 + 8, SOUND, number);
    give(&time, 8), give(all, (size_t)n * 8);
}

static void out(struct track *t, uint32_t number, AVFrame *f) {
    while (avcodec_receive_frame(t->codec, f) >= 0) {
        if (t->codec->codec_type == AVMEDIA_TYPE_VIDEO) picture(t, number, f);
        else samples(t, number, f);
        av_frame_unref(f);
    }
}

int main(void) {
    /* This has to be asked before the lock. */
    long threads = sysconf(_SC_NPROCESSORS_ONLN);
    if (threads > 8) threads = 8;
    if (threads < 1) threads = 1;
    av_log_set_level(AV_LOG_QUIET);
    AVPacket *p = av_packet_alloc();
    AVFrame *f = av_frame_alloc();
    if (!p || !f || lock()) {
        say(OPENED, 0, "this computer cannot lock it in");
        return 1;
    }
    for (;;) {
        uint8_t h[9];
        uint32_t size, number;
        take(h, sizeof h);
        memcpy(&size, h, 4), memcpy(&number, h + 5, 4);
        if (size > MOST || number >= TRACKS) return 1;
        uint8_t *data = av_mallocz((size_t)size + AV_INPUT_BUFFER_PADDING_SIZE);
        if (!data) return 1;
        take(data, size);
        struct track *t = &tracks[number];
        if (h[4] == OPEN) {
            const char *why = start(t, data, size, (int)threads);
            if (*why) drop(t);
            say(OPENED, number, why);
        } else if (t->codec) {
            if (h[4] == DATA && size >= 8) {
                memcpy(&p->pts, data, 8);
                p->data = data + 8, p->size = (int)size - 8;
                /* A damaged one is skipped, like by any player. */
                if (avcodec_send_packet(t->codec, p) == AVERROR(EAGAIN)) out(t, number, f), avcodec_send_packet(t->codec, p);
                p->data = 0, p->size = 0;
                out(t, number, f);
            } else if (h[4] == END) {
                avcodec_send_packet(t->codec, 0);
                out(t, number, f);
            }
            if (h[4] == RESTART || h[4] == END) {
                avcodec_flush_buffers(t->codec);
                swr_free(&t->sound);
            }
        }
        if (h[4] != OPEN) {
            head(1, DONE, number);
            give(&h[4], 1);
        }
        av_free(data);
    }
}
