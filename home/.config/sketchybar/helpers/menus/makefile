include ../common.mk

$(BINDIR)/menus: menus.c
	mkdir -p $(BINDIR)
	$(CC) $(CFLAGS) -framework Carbon $< -o $@
