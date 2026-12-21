# aurora-whole-disk: make install DESTDIR=... PREFIX=/usr
PREFIX ?= /usr
LIBDIR ?= $(PREFIX)/lib/aurora-whole-disk
UNITDIR ?= $(PREFIX)/lib/systemd/system
DRACUTDIR ?= $(PREFIX)/lib/dracut/modules.d/90aurora-whole-disk
INITCPIODIR ?= $(PREFIX)/lib/initcpio
SYSCONFDIR ?= /etc
PYTHON ?= /usr/bin/python3
REPO := ../..

install:
	install -Dm0644 aurora_whole_disk.py $(DESTDIR)$(LIBDIR)/aurora_whole_disk.py
	install -Dm0644 $(REPO)/asahi_firmware/apfs_ro.py $(DESTDIR)$(LIBDIR)/apfs_ro.py
	install -Dm0755 initramfs-runner.sh $(DESTDIR)$(LIBDIR)/initramfs-runner
	install -Dm0644 mkinitcpio/aurora-whole-disk-initramfs.service \
		$(DESTDIR)$(LIBDIR)/initcpio/aurora-whole-disk-initramfs.service
	install -Dm0644 mkinitcpio/aurora-whole-disk-sysroot.conf \
		$(DESTDIR)$(LIBDIR)/initcpio/aurora-whole-disk-sysroot.conf
	if [ -n '$(PRODUCT)' ]; then printf '%s\n' '$(PRODUCT)' > $(DESTDIR)$(LIBDIR)/product; fi
	install -d $(DESTDIR)$(PREFIX)/bin
	printf '#!/bin/sh\nexec %s -I %s/aurora_whole_disk.py "$$@"\n' '$(PYTHON)' '$(LIBDIR)' \
		> $(DESTDIR)$(PREFIX)/bin/aurora-whole-disk
	chmod 0755 $(DESTDIR)$(PREFIX)/bin/aurora-whole-disk
	for u in aurora-whole-disk-move.service aurora-whole-disk-claim.service aurora-whole-disk-grow-luks.service; do \
		install -Dm0644 $$u $(DESTDIR)$(UNITDIR)/$$u && \
		sed -i 's#/usr/bin/aurora-whole-disk#$(PREFIX)/bin/aurora-whole-disk#' $(DESTDIR)$(UNITDIR)/$$u; \
	done
	install -Dm0755 dracut/90aurora-whole-disk/module-setup.sh $(DESTDIR)$(DRACUTDIR)/module-setup.sh
	sed -i -e 's#@PREFIX@#$(PREFIX)#g' -e 's#@LIBDIR@#$(LIBDIR)#g' -e 's#@PYTHON@#$(PYTHON)#g' \
		$(DESTDIR)$(DRACUTDIR)/module-setup.sh
	install -Dm0755 dracut/90aurora-whole-disk/aurora-whole-disk-initramfs.sh \
		$(DESTDIR)$(DRACUTDIR)/aurora-whole-disk-initramfs.sh
	install -Dm0644 mkinitcpio/aurora-whole-disk.install \
		$(DESTDIR)$(INITCPIODIR)/install/aurora-whole-disk
	sed -i -e 's#@PREFIX@#$(PREFIX)#g' -e 's#@LIBDIR@#$(LIBDIR)#g' -e 's#@PYTHON@#$(PYTHON)#g' \
		$(DESTDIR)$(INITCPIODIR)/install/aurora-whole-disk
	install -Dm0644 mkinitcpio/aurora-whole-disk.hook \
		$(DESTDIR)$(INITCPIODIR)/hooks/aurora-whole-disk
	install -Dm0644 mkinitcpio/96-aurora-whole-disk.conf \
		$(DESTDIR)$(SYSCONFDIR)/mkinitcpio.conf.d/96-aurora-whole-disk.conf

check:
	cd $(REPO) && $(PYTHON) -I -m unittest discover -s tests -p 'test_whole_disk.py' -v

# Root only: loop devices, mkfs, mount. Writes a 15 GB sparse image to DIR.
# MODE: fresh (default), interrupted, v2, v2-interrupted, v2-refuse.
image-test:
	./image-test.sh $(DIR) $(DIR)/logs $(or $(MODE),fresh)

guest-test:
	./guest-test.sh

guest-restart:
	./guest-test.sh --restart

guest-restart-luks:
	./guest-test.sh --restart-luks

guest-restart-shrink:
	./guest-test.sh --restart-shrink

guest-restart-shrink-cuts:
	./guest-test.sh --restart-shrink-cuts

vm-test:
	./vm-test.sh "$(DIR)"

.PHONY: install check image-test guest-test guest-restart guest-restart-luks guest-restart-shrink guest-restart-shrink-cuts vm-test
