#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#ifdef __APPLE__
#include <util.h>
#else
#include <pty.h>
#endif

#ifdef __linux__
#include <sys/prctl.h>
#endif

#include <vterm.h>

#define MIN_DIM 4
#define MAX_DIM 500
#define READ_CHUNK 16384
#define MAX_READ_PER_TICK 65536

static volatile sig_atomic_t g_stop = 0;

static void on_signal(int sig) {
	(void)sig;
	g_stop = 1;
}

typedef struct {
	VTerm *vt;
	VTermScreen *screen;
	int master_fd;
	int rows;
	int cols;
	bool *dirty;
	bool has_dirty;
	VTermPos cursor;
	bool cursor_visible;
	VTermColor default_fg;
	VTermColor default_bg;
	VTermColor osc_palette[256];
	bool osc_palette_set[256];
} App;

typedef struct {
	uint8_t fg_r, fg_g, fg_b;
	uint8_t bg_r, bg_g, bg_b;
	uint8_t flags; /* bit 0: bold, bit 1: italic, bit 2: underline */
} StyleKey;

static bool style_eq(StyleKey a, StyleKey b) {
	return a.fg_r == b.fg_r && a.fg_g == b.fg_g && a.fg_b == b.fg_b &&
	       a.bg_r == b.bg_r && a.bg_g == b.bg_g && a.bg_b == b.bg_b &&
	       a.flags == b.flags;
}

static void mark_row_dirty(App *app, int row) {
	if (row >= 0 && row < app->rows && app->dirty) {
		app->dirty[row] = true;
		app->has_dirty = true;
	}
}

static void mark_all_dirty(App *app) {
	if (!app->dirty)
		return;
	for (int r = 0; r < app->rows; r++)
		app->dirty[r] = true;
	app->has_dirty = true;
}

static bool parse_hex_color(const char *s, VTermColor *out) {
	if (!s || s[0] != '#' || strlen(s) != 7)
		return false;
	char *end = NULL;
	unsigned long v = strtoul(s + 1, &end, 16);
	if (!end || *end != '\0')
		return false;
	vterm_color_rgb(out, (uint8_t)((v >> 16) & 0xff), (uint8_t)((v >> 8) & 0xff), (uint8_t)(v & 0xff));
	return true;
}

static void write_all_fd(int fd, const char *buf, size_t len) {
	size_t off = 0;
	while (off < len && !g_stop) {
		ssize_t n = write(fd, buf + off, len - off);
		if (n > 0) {
			off += (size_t)n;
		} else if (n < 0 && errno == EINTR) {
			continue;
		} else if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
			struct pollfd p = { .fd = fd, .events = POLLOUT };
			if (poll(&p, 1, 50) <= 0)
				break;
		} else {
			break;
		}
	}
}

static void on_vterm_output(const char *s, size_t len, void *user) {
	App *app = (App *)user;
	if (app->master_fd >= 0 && len > 0)
		write_all_fd(app->master_fd, s, len);
}

static int cb_damage(VTermRect rect, void *user) {
	App *app = (App *)user;
	for (int r = rect.start_row; r < rect.end_row; r++)
		mark_row_dirty(app, r);
	return 0;
}

static int cb_movecursor(VTermPos pos, VTermPos oldpos, int visible, void *user) {
	App *app = (App *)user;
	mark_row_dirty(app, oldpos.row);
	mark_row_dirty(app, pos.row);
	app->cursor = pos;
	app->cursor_visible = visible != 0;
	return 0;
}

static int cb_settermprop(VTermProp prop, VTermValue *val, void *user) {
	App *app = (App *)user;
	if (prop == VTERM_PROP_CURSORVISIBLE) {
		app->cursor_visible = val->boolean != 0;
		mark_row_dirty(app, app->cursor.row);
	}
	return 0;
}

static int cb_resize(int rows, int cols, void *user) {
	App *app = (App *)user;
	bool *nd = realloc(app->dirty, (size_t)rows * sizeof(bool));
	if (nd)
		app->dirty = nd;
	app->rows = rows;
	app->cols = cols;
	mark_all_dirty(app);
	return 0;
}

static const VTermScreenCallbacks SCREEN_CBS = {
	.damage = cb_damage,
	.movecursor = cb_movecursor,
	.settermprop = cb_settermprop,
	.resize = cb_resize,
};

static int parse_osc4_component(const char *s, size_t len) {
	if (len == 0 || len > 4)
		return -1;
	unsigned int v = 0;
	for (size_t i = 0; i < len; i++) {
		char c = s[i];
		unsigned int d;
		if (c >= '0' && c <= '9') d = (unsigned int)(c - '0');
		else if (c >= 'a' && c <= 'f') d = (unsigned int)(c - 'a' + 10);
		else if (c >= 'A' && c <= 'F') d = (unsigned int)(c - 'A' + 10);
		else return -1;
		v = (v << 4) | d;
	}
	if (len == 1) return (int)(v * 17);
	if (len == 2) return (int)v;
	if (len == 3) return (int)(v >> 4);
	return (int)(v >> 8);
}

/* Handle OSC 4 palette redefinitions (e.g. ncurses init_color in nested vis). */
static int cb_osc_fallback(int command, VTermStringFragment frag, void *user) {
	static char buf[256];
	static size_t len = 0;
	if (command != 4)
		return 0;
	if (frag.initial)
		len = 0;
	size_t room = sizeof(buf) - 1 - len;
	size_t copy = frag.len < room ? frag.len : room;
	if (copy > 0) {
		memcpy(buf + len, frag.str, copy);
		len += copy;
		buf[len] = '\0';
	}
	if (!frag.final)
		return 1;

	App *app = (App *)user;
	VTermState *state = vterm_obtain_state(app->vt);
	char *p = buf;
	while (*p) {
		char *semi = strchr(p, ';');
		if (!semi)
			break;
		int idx = atoi(p);
		p = semi + 1;
		char *next = strchr(p, ';');
		if (next)
			*next = '\0';
		VTermColor col;
		bool ok = false;
		if (strncmp(p, "rgb:", 4) == 0) {
			const char *r_s = p + 4;
			const char *s1 = strchr(r_s, '/');
			const char *s2 = s1 ? strchr(s1 + 1, '/') : NULL;
			if (s1 && s2) {
				int r = parse_osc4_component(r_s, (size_t)(s1 - r_s));
				int g = parse_osc4_component(s1 + 1, (size_t)(s2 - (s1 + 1)));
				int b = parse_osc4_component(s2 + 1, strlen(s2 + 1));
				if (r >= 0 && g >= 0 && b >= 0) {
					vterm_color_rgb(&col, (uint8_t)r, (uint8_t)g, (uint8_t)b);
					ok = true;
				}
			}
		} else if (parse_hex_color(p, &col)) {
			ok = true;
		}
		if (ok && idx >= 0 && idx < 256) {
			app->osc_palette[idx] = col;
			app->osc_palette_set[idx] = true;
			if (idx < 16)
				vterm_state_set_palette_color(state, idx, &col);
			mark_all_dirty(app);
		}
		if (!next)
			break;
		p = next + 1;
	}
	len = 0;
	return 1;
}

static const VTermStateFallbacks STATE_FALLBACKS = {
	.osc = cb_osc_fallback,
};

static size_t encode_utf8(uint32_t cp, char out[4]) {
	if (cp < 0x20 || cp == 0x7f)
		cp = ' ';
	if (cp < 0x80) {
		out[0] = (char)cp;
		return 1;
	} else if (cp < 0x800) {
		out[0] = (char)(0xc0 | (cp >> 6));
		out[1] = (char)(0x80 | (cp & 0x3f));
		return 2;
	} else if (cp < 0x10000) {
		out[0] = (char)(0xe0 | (cp >> 12));
		out[1] = (char)(0x80 | ((cp >> 6) & 0x3f));
		out[2] = (char)(0x80 | (cp & 0x3f));
		return 3;
	} else if (cp <= 0x10ffff) {
		out[0] = (char)(0xf0 | (cp >> 18));
		out[1] = (char)(0x80 | ((cp >> 12) & 0x3f));
		out[2] = (char)(0x80 | ((cp >> 6) & 0x3f));
		out[3] = (char)(0x80 | (cp & 0x3f));
		return 4;
	}
	out[0] = '?';
	return 1;
}

static StyleKey cell_style(App *app, const VTermScreenCell *cell, bool is_cursor) {
	VTermColor fg = cell->fg;
	VTermColor bg = cell->bg;

	if (VTERM_COLOR_IS_DEFAULT_FG(&fg))
		fg = app->default_fg;
	else if (VTERM_COLOR_IS_INDEXED(&fg) && app->osc_palette_set[fg.indexed.idx])
		fg = app->osc_palette[fg.indexed.idx];
	else
		vterm_screen_convert_color_to_rgb(app->screen, &fg);

	if (VTERM_COLOR_IS_DEFAULT_BG(&bg))
		bg = app->default_bg;
	else if (VTERM_COLOR_IS_INDEXED(&bg) && app->osc_palette_set[bg.indexed.idx])
		bg = app->osc_palette[bg.indexed.idx];
	else
		vterm_screen_convert_color_to_rgb(app->screen, &bg);

	bool rev = (cell->attrs.reverse != 0) ^ is_cursor;
	if (rev) {
		VTermColor tmp = fg;
		fg = bg;
		bg = tmp;
	}

	uint8_t flags = 0;
	if (cell->attrs.bold)
		flags |= 1;
	if (cell->attrs.italic)
		flags |= 2;
	if (cell->attrs.underline)
		flags |= 4;

	StyleKey k = {
		.fg_r = fg.rgb.red, .fg_g = fg.rgb.green, .fg_b = fg.rgb.blue,
		.bg_r = bg.rgb.red, .bg_g = bg.rgb.green, .bg_b = bg.rgb.blue,
		.flags = flags,
	};
	return k;
}

static void emit_style(FILE *out, StyleKey k) {
	fprintf(out, "fore:#%02x%02x%02x,back:#%02x%02x%02x",
	        k.fg_r, k.fg_g, k.fg_b, k.bg_r, k.bg_g, k.bg_b);
	if (k.flags & 1)
		fputs(",bold", out);
	if (k.flags & 2)
		fputs(",italics", out);
	if (k.flags & 4)
		fputs(",underlined", out);
}

static void emit_dirty_frame(App *app) {
	if (!app->has_dirty)
		return;
	for (int row = 0; row < app->rows; row++) {
		if (!app->dirty[row])
			continue;
		app->dirty[row] = false;

		fprintf(stdout, "L %d\t", row);
		bool first_run = true;
		StyleKey cur_style = {0};

		int col = 0;
		while (col < app->cols) {
			VTermScreenCell cell;
			VTermPos pos = { .row = row, .col = col };
			memset(&cell, 0, sizeof(cell));
			vterm_screen_get_cell(app->screen, pos, &cell);

			bool is_cur = app->cursor_visible && row == app->cursor.row && col == app->cursor.col;
			StyleKey sk = cell_style(app, &cell, is_cur);

			if (first_run || !style_eq(cur_style, sk)) {
				if (!first_run)
					fputc('\x1e', stdout);
				fprintf(stdout, "%d|", col);
				emit_style(stdout, sk);
				fputc('\x1f', stdout);
				cur_style = sk;
				first_run = false;
			}

			if (cell.chars[0] == 0) {
				fputc(' ', stdout);
			} else {
				for (int i = 0; i < VTERM_MAX_CHARS_PER_CELL && cell.chars[i]; i++) {
					char utf8[4];
					size_t n = encode_utf8(cell.chars[i], utf8);
					fwrite(utf8, 1, n, stdout);
				}
			}

			int step = cell.width > 0 ? cell.width : 1;
			col += step;
		}
		fputc('\n', stdout);
	}
	app->has_dirty = false;
	fputs("F\n", stdout);
	fflush(stdout);
}

static int hex_val(char c) {
	if (c >= '0' && c <= '9') return c - '0';
	if (c >= 'a' && c <= 'f') return c - 'a' + 10;
	if (c >= 'A' && c <= 'F') return c - 'A' + 10;
	return -1;
}

static void handle_cmd_line(App *app, char *line) {
	size_t len = strlen(line);
	while (len > 0 && (line[len - 1] == '\n' || line[len - 1] == '\r'))
		line[--len] = '\0';
	if (len == 0)
		return;

	if (line[0] == 'Q') {
		g_stop = 1;
	} else if (line[0] == 'D') {
		mark_all_dirty(app);
		emit_dirty_frame(app);
	} else if (line[0] == 'R' && line[1] == ' ') {
		int cols = 0, rows = 0;
		if (sscanf(line + 2, "%d %d", &cols, &rows) == 2 &&
		    cols >= MIN_DIM && cols <= MAX_DIM &&
		    rows >= MIN_DIM && rows <= MAX_DIM) {
			struct winsize ws = { .ws_row = (unsigned short)rows, .ws_col = (unsigned short)cols };
			ioctl(app->master_fd, TIOCSWINSZ, &ws);
			vterm_set_size(app->vt, rows, cols);
			vterm_screen_flush_damage(app->screen);
			mark_all_dirty(app);
			emit_dirty_frame(app);
		}
	} else if (line[0] == 'K' && line[1] == ' ') {
		const char *p = line + 2;
		char bytes[1024];
		size_t out_n = 0;
		while (p[0] && p[1] && out_n < sizeof(bytes)) {
			int hi = hex_val(p[0]);
			int lo = hex_val(p[1]);
			if (hi < 0 || lo < 0)
				break;
			bytes[out_n++] = (char)((hi << 4) | lo);
			p += 2;
		}
		if (out_n > 0)
			write_all_fd(app->master_fd, bytes, out_n);
	}
}

static void kill_child_group(pid_t pid) {
	if (pid <= 0)
		return;
	int status = 0;
	if (waitpid(pid, &status, WNOHANG) == pid)
		return;

	kill(-pid, SIGTERM);
	kill(pid, SIGTERM);
	for (int i = 0; i < 25; i++) {
		if (waitpid(pid, &status, WNOHANG) == pid)
			return;
		struct timespec ts = { .tv_sec = 0, .tv_nsec = 10 * 1000 * 1000 };
		nanosleep(&ts, NULL);
	}
	kill(-pid, SIGKILL);
	kill(pid, SIGKILL);
	waitpid(pid, &status, 0);
}

static void apply_palette(VTermState *state, const char *csv) {
	if (!csv || strcmp(csv, "-") == 0)
		return;
	char *copy = strdup(csv);
	if (!copy)
		return;
	int idx = 0;
	char *save = NULL;
	for (char *tok = strtok_r(copy, ",", &save); tok && idx < 16; tok = strtok_r(NULL, ",", &save), idx++) {
		VTermColor col;
		if (parse_hex_color(tok, &col))
			vterm_state_set_palette_color(state, idx, &col);
	}
	free(copy);
}

int main(int argc, char **argv) {
	if (argc < 9 || strcmp(argv[7], "--") != 0) {
		fprintf(stderr, "usage: %s cols rows fg bg palette edit_fifo -- cmd [args...]\n", argv[0]);
		return 2;
	}

#ifdef __linux__
	pid_t parent_before = getppid();
	prctl(PR_SET_PDEATHSIG, SIGTERM);
	if (getppid() != parent_before)
		return 0;
#endif

	struct sigaction sa;
	memset(&sa, 0, sizeof(sa));
	sa.sa_handler = on_signal;
	sigaction(SIGTERM, &sa, NULL);
	sigaction(SIGINT, &sa, NULL);
	sigaction(SIGHUP, &sa, NULL);
	signal(SIGPIPE, SIG_IGN);

	int cols = atoi(argv[1]);
	int rows = atoi(argv[2]);
	if (cols < MIN_DIM) cols = MIN_DIM;
	if (cols > MAX_DIM) cols = MAX_DIM;
	if (rows < MIN_DIM) rows = MIN_DIM;
	if (rows > MAX_DIM) rows = MAX_DIM;

	App app;
	memset(&app, 0, sizeof(app));
	app.rows = rows;
	app.cols = cols;
	app.master_fd = -1;
	app.cursor_visible = true;
	vterm_color_rgb(&app.default_fg, 0xc3, 0xcc, 0xd9);
	vterm_color_rgb(&app.default_bg, 0x1d, 0x20, 0x26);
	parse_hex_color(argv[3], &app.default_fg);
	parse_hex_color(argv[4], &app.default_bg);

	const char *palette_csv = argv[5];
	const char *edit_fifo_path = strcmp(argv[6], "-") == 0 ? NULL : argv[6];
	int edit_fd = -1;
	bool created_fifo = false;

	if (edit_fifo_path) {
		unlink(edit_fifo_path);
		if (mkfifo(edit_fifo_path, 0600) == 0) {
			created_fifo = true;
			/* Open O_RDWR so poll() never sees spurious EOF when no writer is attached. */
			edit_fd = open(edit_fifo_path, O_RDWR | O_NONBLOCK | O_CLOEXEC);
		}
	}

	app.dirty = calloc((size_t)rows, sizeof(bool));
	app.vt = vterm_new(rows, cols);
	if (!app.dirty || !app.vt) {
		fprintf(stderr, "vis-lazygit-pty: allocation failed\n");
		if (edit_fd >= 0) close(edit_fd);
		if (created_fifo) unlink(edit_fifo_path);
		return 1;
	}
	vterm_set_utf8(app.vt, 1);
	vterm_output_set_callback(app.vt, on_vterm_output, &app);

	VTermState *state = vterm_obtain_state(app.vt);
	vterm_state_set_default_colors(state, &app.default_fg, &app.default_bg);
	apply_palette(state, palette_csv);
	vterm_state_set_unrecognised_fallbacks(state, &STATE_FALLBACKS, &app);

	app.screen = vterm_obtain_screen(app.vt);
	vterm_screen_set_callbacks(app.screen, &SCREEN_CBS, &app);
	vterm_screen_enable_altscreen(app.screen, 1);
	vterm_screen_set_damage_merge(app.screen, VTERM_DAMAGE_ROW);
	vterm_screen_set_default_colors(app.screen, &app.default_fg, &app.default_bg);
	vterm_screen_reset(app.screen, 1);

	struct winsize ws = { .ws_row = (unsigned short)rows, .ws_col = (unsigned short)cols };
	pid_t child = forkpty(&app.master_fd, NULL, NULL, &ws);
	if (child < 0) {
		perror("forkpty");
		if (edit_fd >= 0) close(edit_fd);
		if (created_fifo) unlink(edit_fifo_path);
		vterm_free(app.vt);
		free(app.dirty);
		return 1;
	}

	if (child == 0) {
		if (edit_fd >= 0) close(edit_fd);
		signal(SIGTERM, SIG_DFL);
		signal(SIGINT, SIG_DFL);
		signal(SIGHUP, SIG_DFL);
		signal(SIGPIPE, SIG_DFL);
		signal(SIGQUIT, SIG_DFL);

		setenv("TERM", "xterm-256color", 1);
		setenv("COLORTERM", "truecolor", 1);
		if (edit_fifo_path)
			setenv("VIS_LAZYGIT_EDIT_FIFO", edit_fifo_path, 1);

		execvp(argv[8], argv + 8);
		fprintf(stderr, "exec %s failed: %s\n", argv[8], strerror(errno));
		_exit(127);
	}

	fcntl(app.master_fd, F_SETFL, fcntl(app.master_fd, F_GETFL, 0) | O_NONBLOCK);
	fcntl(STDIN_FILENO, F_SETFL, fcntl(STDIN_FILENO, F_GETFL, 0) | O_NONBLOCK);

	char in_buf[4096];
	size_t in_len = 0;
	char edit_buf[4096];
	size_t edit_len = 0;
	int exit_code = 0;
	bool child_exited = false;

	while (!g_stop) {
		struct pollfd pfds[3];
		int nfds = 0;

		int idx_pty = nfds++;
		pfds[idx_pty].fd = app.master_fd;
		pfds[idx_pty].events = POLLIN;

		int idx_in = nfds++;
		pfds[idx_in].fd = STDIN_FILENO;
		pfds[idx_in].events = POLLIN;

		int idx_edit = -1;
		if (edit_fd >= 0) {
			idx_edit = nfds++;
			pfds[idx_edit].fd = edit_fd;
			pfds[idx_edit].events = POLLIN;
		}

		int r = poll(pfds, (nfds_t)nfds, 100);
		if (r < 0) {
			if (errno == EINTR)
				continue;
			break;
		}

		/* Drain PTY output and emit one coalesced dirty frame. */
		if (pfds[idx_pty].revents & (POLLIN | POLLHUP)) {
			char buf[READ_CHUNK];
			size_t total = 0;
			bool pty_eof = false;
			while (total < MAX_READ_PER_TICK) {
				ssize_t n = read(app.master_fd, buf, sizeof(buf));
				if (n > 0) {
					vterm_input_write(app.vt, buf, (size_t)n);
					total += (size_t)n;
				} else if (n == 0) {
					pty_eof = true;
					break;
				} else if (errno == EINTR) {
					continue;
				} else if (errno == EAGAIN || errno == EWOULDBLOCK) {
					break;
				} else {
					pty_eof = true;
					break;
				}
			}
			vterm_screen_flush_damage(app.screen);
			emit_dirty_frame(&app);
			if (pty_eof)
				break;
		}

		/* Read control commands from Lua on stdin. */
		if (pfds[idx_in].revents & (POLLIN | POLLHUP | POLLERR)) {
			for (;;) {
				if (in_len >= sizeof(in_buf) - 1) {
					in_buf[in_len] = '\0';
					handle_cmd_line(&app, in_buf);
					in_len = 0;
				}
				ssize_t n = read(STDIN_FILENO, in_buf + in_len, sizeof(in_buf) - 1 - in_len);
				if (n > 0) {
					in_len += (size_t)n;
					in_buf[in_len] = '\0';
					char *nl;
					while ((nl = memchr(in_buf, '\n', in_len)) != NULL) {
						*nl = '\0';
						handle_cmd_line(&app, in_buf);
						size_t consumed = (size_t)(nl - in_buf) + 1;
						memmove(in_buf, nl + 1, in_len - consumed);
						in_len -= consumed;
						in_buf[in_len] = '\0';
					}
				} else if (n == 0) {
					/* Parent closed our stdin: shut down immediately so nothing lingers. */
					g_stop = 1;
					break;
				} else if (errno == EINTR) {
					continue;
				} else {
					break;
				}
			}
		}

		/* Read edit-back requests written by lazygit's os.edit helper. */
		if (idx_edit >= 0 && (pfds[idx_edit].revents & POLLIN)) {
			for (;;) {
				if (edit_len >= sizeof(edit_buf) - 1)
					edit_len = 0;
				ssize_t n = read(edit_fd, edit_buf + edit_len, sizeof(edit_buf) - 1 - edit_len);
				if (n > 0) {
					edit_len += (size_t)n;
					edit_buf[edit_len] = '\0';
					char *nl;
					while ((nl = memchr(edit_buf, '\n', edit_len)) != NULL) {
						*nl = '\0';
						if (edit_buf[0] != '\0') {
							fprintf(stdout, "E %s\n", edit_buf);
							fflush(stdout);
						}
						size_t consumed = (size_t)(nl - edit_buf) + 1;
						memmove(edit_buf, nl + 1, edit_len - consumed);
						edit_len -= consumed;
						edit_buf[edit_len] = '\0';
					}
				} else if (n < 0 && errno == EINTR) {
					continue;
				} else {
					break;
				}
			}
		}

		int status = 0;
		if (waitpid(child, &status, WNOHANG) == child) {
			child_exited = true;
			if (WIFEXITED(status))
				exit_code = WEXITSTATUS(status);
			break;
		}
	}

	if (!child_exited)
		kill_child_group(child);

	if (app.master_fd >= 0)
		close(app.master_fd);
	if (edit_fd >= 0)
		close(edit_fd);
	if (created_fifo)
		unlink(edit_fifo_path);
	vterm_free(app.vt);
	free(app.dirty);
	return exit_code;
}
