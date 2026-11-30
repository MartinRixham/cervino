/*
 * boot-splash: covers the screen, in libadwaita's dark style with a
 * spinner, from the end of the boot until the display manager's display
 * server has taken the screen, then runs a command (tty1's getty).
 *
 *   boot-splash command [argument...]
 *
 * /etc/inittab runs it on tty1, which is its standard input, in front of
 * tty1's getty: init starts the gettys once OpenRC's default runlevel has
 * started, GDM among it, and GDM's display server takes a few seconds more
 * to come up on the screen, which showed tty1's login prompt until then.
 * This draws on /dev/fb0, as passphrase-prompt does, with tty1 in graphics
 * mode so that the kernel doesn't draw the getty's prompt over it, until a
 * display server's socket appears (/run/user/UID/wayland-0, or an X
 * server's), which it creates after taking the screen (DRM master). GDM's
 * display runs on a VT of its own, so tty1 goes back to text mode then,
 * off screen, and the console redraws it when it is switched back to (at
 * shutdown, when GDM stops: OpenRC's messages, not the splash's last
 * frame). Only if the display server is on tty1 itself is tty1 left in
 * graphics mode, for elogind to put back in text mode when its session
 * ends. The screen keeps what this drew until the display server first
 * draws, so there is no flash of the console between them.
 *
 * It gives up, and puts tty1 back in text mode, when GDM isn't running (or
 * stops), or hasn't taken the screen after two minutes, so a login prompt
 * is there when there is no desktop. It shows once a boot: it says how it
 * ended in /run/cervino-boot-splash, and when that is there, as when init
 * starts tty1's getty again after a logout, it runs the command at once;
 * as it does when it can't draw (no framebuffer, or tty1 isn't on screen).
 */
#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <glob.h>
#include <linux/fb.h>
#include <linux/kd.h>
#include <linux/vt.h>
#include <math.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/sysmacros.h>
#include <time.h>
#include <unistd.h>

#define MARKER "/run/cervino-boot-splash"
#define TIMEOUT_MS 120000
/* How long the spinner turns on once the display server is up: until it
 * first draws, which replaces it, so it isn't seen to stop. */
#define LINGER_MS 5000
#define FRAME_MS 33

/* libadwaita's dark style, as passphrase-prompt has it. */
#define WINDOW_BG 0x222226 /* @window_bg_color */
#define FG 0xffffff        /* @window_fg_color */

static struct {
	int fd;
	uint8_t *mem;
	size_t len;
	struct fb_var_screeninfo var;
	struct fb_fix_screeninfo fix;
	int w, h;
} fb;
static float scale = 1;
static volatile sig_atomic_t quit;

static void on_signal(int sig)
{
	(void)sig;
	quit = 1;
}

static long now_ms(void)
{
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return ts.tv_sec * 1000L + ts.tv_nsec / 1000000;
}

static float clampf(float v, float lo, float hi)
{
	return v < lo ? lo : v > hi ? hi : v;
}

/* --- The framebuffer ---------------------------------------------------- */

static int open_fb(void)
{
	fb.fd = open("/dev/fb0", O_RDWR | O_CLOEXEC);
	if (fb.fd < 0 || ioctl(fb.fd, FBIOGET_VSCREENINFO, &fb.var) ||
	    ioctl(fb.fd, FBIOGET_FSCREENINFO, &fb.fix))
		return -1;
	struct fb_var_screeninfo *v = &fb.var;
	if (fb.fix.type != FB_TYPE_PACKED_PIXELS || fb.fix.visual != FB_VISUAL_TRUECOLOR ||
	    (v->bits_per_pixel != 16 && v->bits_per_pixel != 24 && v->bits_per_pixel != 32) ||
	    !v->red.length || v->red.length > 8 || !v->green.length || v->green.length > 8 ||
	    !v->blue.length || v->blue.length > 8)
		return -1;
	fb.w = (int)v->xres;
	fb.h = (int)v->yres;
	fb.len = fb.fix.smem_len;
	if ((size_t)(v->yoffset + v->yres) * fb.fix.line_length > fb.len)
		return -1;
	fb.mem = mmap(NULL, fb.len, PROT_READ | PROT_WRITE, MAP_SHARED, fb.fd, 0);
	if (fb.mem == MAP_FAILED)
		return -1;

	/* Twice the size on a high-density screen, as GNOME would choose. */
	int dense;
	if ((int)v->width > 0 && (int)v->height > 0)
		dense = fb.w * 25.4f / v->width >= 192 && fb.h >= 1200;
	else
		dense = fb.h >= 2000;
	scale = dense ? 2 : 1;
	return 0;
}

/* 0xRRGGBB in the framebuffer's format. */
static uint32_t pack(uint32_t c)
{
	struct fb_var_screeninfo *v = &fb.var;
	uint32_t r = c >> 16 & 0xff, g = c >> 8 & 0xff, b = c & 0xff;
	return (r >> (8 - v->red.length)) << v->red.offset |
	       (g >> (8 - v->green.length)) << v->green.offset |
	       (b >> (8 - v->blue.length)) << v->blue.offset;
}

static uint8_t *pixel(int x, int y)
{
	int bpp = (fb.var.bits_per_pixel + 7) / 8;
	return fb.mem + (size_t)(y + fb.var.yoffset) * fb.fix.line_length +
	       (size_t)(x + fb.var.xoffset) * bpp;
}

static void fill(uint32_t c)
{
	int bpp = (fb.var.bits_per_pixel + 7) / 8;
	uint32_t p = pack(c);
	for (int j = 0; j < fb.h; j++) {
		uint8_t *row = pixel(0, j);
		for (int i = 0; i < fb.w; i++)
			memcpy(row + (size_t)i * bpp, &p, bpp); /* little-endian */
	}
}

static uint32_t mix(uint32_t d, uint32_t c, float a)
{
	uint32_t o = 0;
	for (int s = 0; s < 24; s += 8) {
		float dc = (d >> s) & 0xff, sc = (c >> s) & 0xff;
		o |= (uint32_t)lroundf(dc + (sc - dc) * a) << s;
	}
	return o;
}

/* --- The spinner -------------------------------------------------------- */

static float ease(float x)
{
	x = clampf(x, 0, 1);
	return 0.5f - 0.5f * cosf((float)M_PI * x);
}

/*
 * After AdwSpinner: a faint ring, and an arc on it that grows from its head
 * and then shrinks from its tail, a cycle every 1.2 s, while the whole
 * turns once every 2 s; round ends. Angles in turns, clockwise from the top.
 * Drawn centred, size pixels square.
 */
static void draw_spinner(long ms, float size)
{
	float t = ms / 1000.0f, cycle = 1.2f;
	float c = floorf(t / cycle), p = fmodf(t, cycle) / cycle;
	float head = c * 0.75f + 0.05f + 0.75f * ease(p * 2);
	float tail = c * 0.75f + 0.75f * ease(p * 2 - 1);
	float start = tail + t / 2, len = head - tail;

	float R = size / 2 - size / 16, half = size / 16; /* the ring's radius, half its width */
	float cx = fb.w / 2.0f, cy = fb.h / 2.0f;
	float a0 = 2 * (float)M_PI * start, a1 = 2 * (float)M_PI * (start + len);
	float e0x = cx + R * sinf(a0), e0y = cy - R * cosf(a0);
	float e1x = cx + R * sinf(a1), e1y = cy - R * cosf(a1);
	int bpp = (fb.var.bits_per_pixel + 7) / 8;
	int x0 = (int)floorf(cx - size / 2), y0 = (int)floorf(cy - size / 2);
	int x1 = (int)ceilf(cx + size / 2), y1 = (int)ceilf(cy + size / 2);

	for (int j = y0 < 0 ? 0 : y0; j < y1 && j < fb.h; j++) {
		uint8_t *row = pixel(0, j);
		for (int i = x0 < 0 ? 0 : x0; i < x1 && i < fb.w; i++) {
			float px = i + 0.5f - cx, py = j + 0.5f - cy;
			float ring = fabsf(hypotf(px, py) - R) - half;
			float ang = atan2f(px, -py) / (2 * (float)M_PI);
			float off = fmodf(ang - start, 1);
			if (off < 0)
				off += 1;
			float arc = off <= len ? ring :
				fminf(hypotf(i + 0.5f - e0x, j + 0.5f - e0y),
				      hypotf(i + 0.5f - e1x, j + 0.5f - e1y)) - half;
			uint32_t col = mix(WINDOW_BG, FG, 0.15f * clampf(0.5f - ring, 0, 1));
			col = mix(col, FG, clampf(0.5f - arc, 0, 1));
			uint32_t v = pack(col);
			memcpy(row + (size_t)i * bpp, &v, bpp);
		}
	}
}

/* --- What the display manager is doing ---------------------------------- */

static int gdm_running(void)
{
	DIR *d = opendir("/proc");
	struct dirent *e;
	int found = 0;
	if (!d)
		return 1; /* can't tell: wait for it */
	while (!found && (e = readdir(d))) {
		char path[300], comm[32];
		if (e->d_name[0] < '1' || e->d_name[0] > '9')
			continue;
		snprintf(path, sizeof path, "/proc/%s/comm", e->d_name);
		FILE *f = fopen(path, "re");
		if (!f)
			continue;
		if (fgets(comm, sizeof comm, f) && strcmp(comm, "gdm\n") == 0)
			found = 1;
		fclose(f);
	}
	closedir(d);
	return found;
}

/* Whether a display server is up: its socket is there. */
static int display_up(void)
{
	static const char *const patterns[] = {
		"/run/user/*/wayland-[0-9]", "/tmp/.X11-unix/X[0-9]*",
	};
	int up = 0;
	for (size_t k = 0; !up && k < sizeof patterns / sizeof *patterns; k++) {
		glob_t g;
		if (glob(patterns[k], GLOB_NOSORT, NULL, &g) != 0)
			continue;
		for (size_t i = 0; !up && i < g.gl_pathc; i++) {
			struct stat st;
			up = stat(g.gl_pathv[i], &st) == 0 && S_ISSOCK(st.st_mode);
		}
		globfree(&g);
	}
	return up;
}

/* --- The splash --------------------------------------------------------- */

/* Shows the splash until the display manager has the screen, and says how
 * it ended. */
static const char *splash(void)
{
	struct stat st;
	struct vt_stat vs;
	if (!gdm_running())
		return "no display manager";
	if (ioctl(STDIN_FILENO, KDGKBTYPE, &(char){0}) || fstat(STDIN_FILENO, &st) ||
	    ioctl(STDIN_FILENO, VT_GETSTATE, &vs) || major(st.st_rdev) != 4 ||
	    minor(st.st_rdev) != vs.v_active)
		return "not on screen";
	if (display_up())
		return "display server already up";
	if (open_fb())
		return "no framebuffer";

	struct sigaction sa = { .sa_handler = on_signal };
	sigaction(SIGTERM, &sa, NULL);
	sigaction(SIGHUP, &sa, NULL);
	sigaction(SIGINT, &sa, NULL);

	if (ioctl(STDIN_FILENO, KDSETMODE, KD_GRAPHICS))
		return "no graphics mode";
	ioctl(fb.fd, FBIOBLANK, FB_BLANK_UNBLANK);
	fill(WINDOW_BG);

	long start = now_ms(), checked = 0, up = -1;
	const char *result = NULL;
	for (;;) {
		long t = now_ms();
		draw_spinner(t - start, 48 * scale);
		if (up >= 0 && t - up >= LINGER_MS) {
			static char how[32];
			if (ioctl(STDIN_FILENO, VT_GETSTATE, &vs) == 0 &&
			    vs.v_active == minor(st.st_rdev))
				return "handed over on tty1";
			ioctl(STDIN_FILENO, KDSETMODE, KD_TEXT);
			snprintf(how, sizeof how, "handed over on tty%u", vs.v_active);
			return how;
		}
		if (quit) {
			result = "stopped";
			break;
		}
		if (up < 0 && t - checked >= 250) {
			checked = t;
			if (display_up()) {
				up = t;
			} else if (!gdm_running()) {
				result = "display manager stopped";
				break;
			} else if (t - start >= TIMEOUT_MS) {
				result = "timed out";
				break;
			}
		}
		nanosleep(&(struct timespec){ 0, FRAME_MS * 1000000L }, NULL);
	}

	/* The screen as the console left it, so that its prompt shows. */
	fill(0);
	ioctl(STDIN_FILENO, KDSETMODE, KD_TEXT);
	return result;
}

int main(int argc, char **argv)
{
	if (argc < 2) {
		fprintf(stderr, "usage: %s command [argument...]\n", argv[0]);
		return 2;
	}
	int marker = open(MARKER, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0644);
	if (marker >= 0) {
		const char *how = splash();
		dprintf(marker, "%s\n", how);
		close(marker);
		if (quit)
			return 1;
		/* The display server's own, from here on. */
		signal(SIGTERM, SIG_DFL);
		signal(SIGHUP, SIG_DFL);
		signal(SIGINT, SIG_DFL);
	}
	execv(argv[1], argv + 1);
	fprintf(stderr, "%s: %s: %s\n", argv[0], argv[1], strerror(errno));
	return 127;
}
