# install.sh uses the defaults below; the AUR package sets /usr and
# /usr/lib/systemd/system.
#
# SYSTEMDDIR doesn't follow PREFIX because systemd keeps an administrator's
# units in /etc/systemd/system whatever the prefix.

PREFIX     ?= /usr/local
BINDIR     ?= $(PREFIX)/bin
SYSTEMDDIR ?= /etc/systemd/system
DESTDIR    ?=

INSTALL    ?= install

.PHONY: all install uninstall clean

all: autocake.service

# ExecStart and ExecStop have to point at the BINDIR being installed to.
autocake.service: autocake.service.in
	sed 's|@BINDIR@|$(BINDIR)|g' $< > $@

# The symlink is relative so that it still works after staging in DESTDIR.
install: autocake.service
	$(INSTALL) -Dm755 autocake.sh $(DESTDIR)$(BINDIR)/autocake
	ln -sf autocake $(DESTDIR)$(BINDIR)/autocake-off
	$(INSTALL) -Dm644 autocake.service $(DESTDIR)$(SYSTEMDDIR)/autocake.service

uninstall:
	rm -f $(DESTDIR)$(BINDIR)/autocake
	rm -f $(DESTDIR)$(BINDIR)/autocake-off
	rm -f $(DESTDIR)$(SYSTEMDDIR)/autocake.service

clean:
	rm -f autocake.service
