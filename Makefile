CC ?= cc
CFLAGS ?= -O2 -Wall -Wextra -Werror

VTERM_CFLAGS ?= $(shell pkg-config --cflags vterm 2>/dev/null)
VTERM_LIBS ?= $(shell pkg-config --libs vterm 2>/dev/null || echo -lvterm)

UNAME_S := $(shell uname -s)
ifeq ($(UNAME_S),Linux)
	PTY_LIBS ?= -lutil
else
	PTY_LIBS ?=
endif

all: vis-lazygit-pty

vis-lazygit-pty: pty.c
	$(CC) $(CFLAGS) $(VTERM_CFLAGS) -o $@ $< $(VTERM_LIBS) $(PTY_LIBS)

test: vis-lazygit-pty
	./test/test.sh

clean:
	rm -f vis-lazygit-pty

.PHONY: all test clean
