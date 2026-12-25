#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
# Every check that needs no virtual machine.
set -eu
python3 tools/make_vectors.py --check
python3 -m unittest discover -q -s tests
zig fmt --check build.zig common loader probe
zig build test --summary all
