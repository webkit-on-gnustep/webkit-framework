# Copyright (C) 2026 Joseph Maloney
# SPDX-License-Identifier: BSD-2-Clause
#
# WebKit.framework for GNUstep, built against an installed webkit-engine SDK
# (gmake install in webkit-engine puts it in a domain). With GNUstep.sh
# sourced:
#
#   gmake
#   gmake install                     # LOCAL, or GNUSTEP_INSTALLATION_DOMAIN=...
#
# The engine is found through pkg-config in the domains' Libraries/pkgconfig
# (or PKG_CONFIG_PATH): its .pc files bring the engine's own GLib and libsoup.

include $(GNUSTEP_MAKEFILES)/common.make

FRAMEWORK_NAME = WebKit
WebKit_CURRENT_VERSION_NAME = 0
WebKit_OBJC_FILES = \
	Sources/GSWebDMABuf.m \
	Sources/GSWebNotification.m \
	Sources/GSWebRunLoop.m \
	Sources/WebBackForwardList.m \
	Sources/WebCertificate.m \
	Sources/WebDataSource.m \
	Sources/WebDataStore.m \
	Sources/WebDownload.m \
	Sources/WebFrame.m \
	Sources/WebPreferences.m \
	Sources/WebUserContent.m \
	Sources/WebView.m
WebKit_HEADER_FILES_DIR = Sources
WebKit_HEADER_FILES = \
	WebKit.h \
	WebView.h \
	WebBackForwardList.h \
	WebCertificate.h \
	WebDataSource.h \
	WebDataStore.h \
	WebDownload.h \
	WebFrame.h \
	WebPreferences.h \
	WebUserContent.h

# WebView's API takes blocks, as Apple's does: clang only (GNUstep built
# with clang and libobjc2, as on FreeBSD, NextBSD and Gershwin; Debian's
# GNUstep packages use GCC).
ifeq ($(findstring clang,$(shell $(CC) --version 2>/dev/null | head -1)),)
$(error WebKit.framework needs clang (Objective-C blocks), and this GNUstep compiles with $(CC))
endif

# The engine's .pc files, in every domain's Libraries and PKG_CONFIG_PATH.
#
# With DESTDIR (a package build, or Software.app installing the engine and
# then this into a staging folder before copying both into place), an engine
# installed into DESTDIR comes first. Its .pc files name the folders it will
# have once in place, so -I and -L folders that are in DESTDIR are taken
# from there; the RUNPATH stays the real folder.
ENGINE_PC = wpe-webkit-2.0 wpe-platform-2.0 wpe-platform-headless-2.0
ENGINE_DOMAINS = USER LOCAL NETWORK SYSTEM
#
# ENGINE_ARCH_DIR=<dir> (opt-in, unset by default): an engine installed with
# webkit-engine's SDK_ARCH_DIR=<dir>, in the domains' Libraries/<dir>, is
# looked for first. NextBSD's Software.app sets both for its universal
# installs (an engine per architecture in one domain).
ENGINE_PLAIN_LIBS := $(foreach d,$(ENGINE_DOMAINS),$(shell gnustep-config --variable=GNUSTEP_$(d)_LIBRARIES))
ENGINE_PLAIN_HEADERS := $(foreach d,$(ENGINE_DOMAINS),$(shell gnustep-config --variable=GNUSTEP_$(d)_HEADERS))
ENGINE_DOMAIN_LIBS := $(if $(ENGINE_ARCH_DIR),$(addsuffix /$(ENGINE_ARCH_DIR),$(ENGINE_PLAIN_LIBS))) $(ENGINE_PLAIN_LIBS)
ENGINE_DOMAIN_HEADERS := $(if $(ENGINE_ARCH_DIR),$(addsuffix /$(ENGINE_ARCH_DIR),$(ENGINE_PLAIN_HEADERS))) $(ENGINE_PLAIN_HEADERS)
ENGINE_PKG_CONFIG_PATH := $(subst $(eval) ,:,$(strip $(if $(DESTDIR),$(addprefix $(DESTDIR),$(addsuffix /pkgconfig,$(ENGINE_DOMAIN_LIBS)))) $(addsuffix /pkgconfig,$(ENGINE_DOMAIN_LIBS))))$(if $(PKG_CONFIG_PATH),:$(PKG_CONFIG_PATH))
ENGINE_STAGED = $(if $(DESTDIR),$(foreach f,$(ENGINE_DOMAIN_LIBS) $(ENGINE_DOMAIN_HEADERS),$(if $(wildcard $(DESTDIR)$(f)),-e 's|\([-][IL]\)$(f)|\1$(DESTDIR)$(f)|g')))
ENGINE_FIX_PATHS = $(if $(strip $(ENGINE_STAGED)),| sed $(ENGINE_STAGED))
ENGINE_CFLAGS := $(shell PKG_CONFIG_PATH='$(ENGINE_PKG_CONFIG_PATH)' pkg-config --cflags $(ENGINE_PC) $(ENGINE_FIX_PATHS))
ENGINE_LIBS := $(shell PKG_CONFIG_PATH='$(ENGINE_PKG_CONFIG_PATH)' pkg-config --libs $(ENGINE_PC) $(ENGINE_FIX_PATHS))
# The engine's own folder too, ahead of any other libWPEWebKit on the
# library path (a system one in another domain, say).
ENGINE_LIBDIR := $(shell PKG_CONFIG_PATH='$(ENGINE_PKG_CONFIG_PATH)' pkg-config --variable=libdir wpe-webkit-2.0)
ENGINE_PC_FILE := $(firstword $(wildcard $(addsuffix /wpe-webkit-2.0.pc,$(subst :, ,$(ENGINE_PKG_CONFIG_PATH)))))
# Cleaning needs no engine.
# (gnustep-make runs itself again for a clean, with goals such as
# WebKit.clean.framework.variables.)
ENGINE_NEEDED := $(strip $(foreach g,$(if $(MAKECMDGOALS),$(MAKECMDGOALS),all),$(if $(findstring clean,$(g)),,$(g))))
ifneq ($(ENGINE_NEEDED),)
ifeq ($(ENGINE_PC_FILE),)
$(error no webkit-engine SDK found: install one into a GNUstep domain (webkit-engine: gmake install), or set PKG_CONFIG_PATH)
endif
ifeq ($(ENGINE_LIBS),)
$(error the webkit-engine SDK ($(ENGINE_PC_FILE)) needs what pkg-config reports above (xkbcommon's headers, for one: libxkbcommon-dev or libxkbcommon))
endif
endif

# libWebKit finds the engine (and the GLib and libsoup in its runtime
# folder) by RUNPATHs relative to itself, never by the folders it was built
# against: a domain may be seen under another path (a server's /Local is a
# client's /Network) or moved. The engine's .pc file adds an absolute
# RUNPATH; it is left out.
#
# Where libWebKit ends up: the framework's Versions/0, or the folder for its
# architecture in it (gnustep-make's when not flattened, or ENGINE_ARCH_DIR,
# where NextBSD's Software.app moves it for a universal install); and the
# link to it in the domain's Libraries, which is $ORIGIN where the loader
# doesn't resolve links (glibc).
comma := ,
ENGINE_RUNTIMEDIR := $(shell PKG_CONFIG_PATH='$(ENGINE_PKG_CONFIG_PATH)' pkg-config --variable=runtimedir wpe-webkit-2.0)
# The folders libWebKit is installed into, as they are once in place:
# gnustep-make puts DESTDIR in front of them for a staged install (Software.app
# stages every install), and a path worked out from the staging folder climbs
# to / and names the domain again.
WEBKIT_FRAMEWORKS = $(if $(DESTDIR),$(patsubst $(DESTDIR)%,%,$(GNUSTEP_FRAMEWORKS)),$(GNUSTEP_FRAMEWORKS))
WEBKIT_LIBRARIES = $(if $(DESTDIR),$(patsubst $(DESTDIR)%,%,$(GNUSTEP_LIBRARIES)),$(GNUSTEP_LIBRARIES))
WEBKIT_ARCH_DIR = $(if $(ENGINE_ARCH_DIR),$(ENGINE_ARCH_DIR),$(if $(filter no,$(GNUSTEP_IS_FLATTENED)),$(GNUSTEP_TARGET_LDIR)))
WEBKIT_VERSION_DIR = $(WEBKIT_FRAMEWORKS)/WebKit.framework/Versions/$(WebKit_CURRENT_VERSION_NAME)
WEBKIT_LIB_DIRS = $(WEBKIT_VERSION_DIR) \
	$(if $(WEBKIT_ARCH_DIR),$(WEBKIT_VERSION_DIR)/$(WEBKIT_ARCH_DIR)) \
	$(WEBKIT_LIBRARIES)$(if $(WEBKIT_ARCH_DIR),/$(WEBKIT_ARCH_DIR))
# The path from folder $(1) to folder $(2), both absolute: ../../x/y.
relative_path = $(shell sh '$(CURDIR)/relative-path.sh' '$(1)' '$(2)')
ENGINE_RUNPATHS = $(sort $(foreach d,$(WEBKIT_LIB_DIRS),$(foreach e,$(ENGINE_LIBDIR) $(ENGINE_RUNTIMEDIR),$$ORIGIN/$(call relative_path,$(d),$(e)))))
ENGINE_RUNPATH_FLAGS = $(foreach r,$(ENGINE_RUNPATHS),-Wl$(comma)-rpath$(comma)'$(r)')
ENGINE_LIBS_NO_RUNPATH = $(filter-out -Wl$(comma)-rpath$(comma)%,$(ENGINE_LIBS))

# What the view needs of the system besides the engine: cairo, which paints a
# frame as the GNUstep backend does, and Xlib, XCB and DRI3, through which a
# frame the GPU drew goes into the X server without a copy (GSWebDMABuf.m).
WRAPPER_PC = cairo cairo-xlib-xrender x11-xcb xcb-dri3 xrender
WRAPPER_CFLAGS := $(shell pkg-config --cflags $(WRAPPER_PC) 2>/dev/null)
WRAPPER_LIBS := $(shell pkg-config --libs $(WRAPPER_PC) 2>/dev/null)
ifneq ($(ENGINE_NEEDED),)
ifeq ($(WRAPPER_LIBS),)
$(error pkg-config does not know all of $(WRAPPER_PC): install the headers of cairo, libX11, libxcb and libXrender)
endif
endif

WebKit_OBJCFLAGS += $(ENGINE_CFLAGS) $(WRAPPER_CFLAGS)
# dladdr, to find the web process extension next to libWebKit: in libc on the
# BSDs, in libdl before glibc 2.34.
WEBKIT_DL_LIBS = $(if $(filter Linux,$(shell uname -s)),-ldl)

WebKit_LIBRARIES_DEPEND_UPON += $(WEBKIT_DL_LIBS) $(ENGINE_RUNPATH_FLAGS) $(ENGINE_LIBS_NO_RUNPATH) $(WRAPPER_LIBS) $(GUI_LIBS) $(FND_LIBS) $(OBJC_LIBS) $(SYSTEM_LIBS)

include $(GNUSTEP_MAKEFILES)/framework.make

# The web process extension WebKit loads into every web process (it adds
# the headers an application asks for to each request). WebView finds it in
# WebProcessExtensions next to libWebKit, so it goes into each folder
# libWebKit is installed in. Its symbols come from the web process; nothing
# is linked in.
WEBKIT_EXTENSION = $(CURDIR)/obj/WebProcessExtensions/libGSWebProcessExtension.so

after-all:: $(WEBKIT_EXTENSION)

$(WEBKIT_EXTENSION): Sources/GSWebProcessExtension.c
	mkdir -p $(dir $@)
	$(CC) -shared -fPIC -o $@ $< $(ENGINE_CFLAGS)

after-install::
	for d in '$(DESTDIR)$(WEBKIT_VERSION_DIR)' $(if $(WEBKIT_ARCH_DIR),'$(DESTDIR)$(WEBKIT_VERSION_DIR)/$(WEBKIT_ARCH_DIR)'); do \
	  if [ -e "$$d/libWebKit.so" ]; then \
	    mkdir -p "$$d/WebProcessExtensions" && cp -p '$(WEBKIT_EXTENSION)' "$$d/WebProcessExtensions/" || exit 1; \
	  fi; \
	done
