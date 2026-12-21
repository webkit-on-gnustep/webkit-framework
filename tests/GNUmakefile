# Copyright (C) 2026 Joseph Maloney
# SPDX-License-Identifier: BSD-2-Clause
#
# link-check against the installed framework (gmake install first).

include $(GNUSTEP_MAKEFILES)/common.make

TOOL_NAME = link-check render-check
link-check_OBJC_FILES = link-check.m
link-check_TOOL_LIBS = -lWebKit -lgnustep-gui
# Needs a display: see render-check.m.
render-check_OBJC_FILES = render-check.m
render-check_TOOL_LIBS = -lWebKit -lgnustep-gui

include $(GNUSTEP_MAKEFILES)/tool.make
