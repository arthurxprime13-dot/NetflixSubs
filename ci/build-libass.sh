#!/bin/bash
# Builds libass and its dependencies (FreeType, FriBidi, HarfBuzz) as static
# arm64 iOS libraries into $1 (lib/*.a, include/ass/*.h).
set -euo pipefail

PREFIX="$1"
LIBASS_VERSION="${LIBASS_VERSION:-0.17.5}"
HERE="$(cd "$(dirname "$0")" && pwd)"
WORK="$(mktemp -d)"

cd "$WORK"
git clone --depth 1 --branch "$LIBASS_VERSION" https://github.com/libass/libass.git
cd libass

# libass does not bundle its dependencies; take them from Meson's WrapDB and
# build them as subprojects.
mkdir -p subprojects
meson wrap install freetype2
meson wrap install fribidi
meson wrap install harfbuzz

meson setup build \
  --cross-file "${CROSS_FILE:-$HERE/ios-arm64.txt}" \
  --prefix "$PREFIX" \
  --buildtype release \
  --default-library static \
  --wrap-mode forcefallback \
  -Dfontconfig=disabled \
  -Ddirectwrite=disabled \
  -Dcoretext=enabled \
  -Dasm=disabled \
  -Dlibunibreak=disabled \
  -Dtest=disabled \
  -Dcompare=disabled \
  -Dprofile=disabled \
  -Dfuzz=disabled \
  -Dcheckasm=disabled \
  -Dfreetype2:brotli=disabled \
  -Dfreetype2:bzip2=disabled \
  -Dfreetype2:png=disabled \
  -Dfreetype2:harfbuzz=disabled \
  -Dfreetype2:hvf=disabled \
  -Dfribidi:docs=false \
  -Dfribidi:bin=false \
  -Dfribidi:tests=false \
  -Dharfbuzz:glib=disabled \
  -Dharfbuzz:gobject=disabled \
  -Dharfbuzz:cairo=disabled \
  -Dharfbuzz:icu=disabled \
  -Dharfbuzz:tests=disabled \
  -Dharfbuzz:docs=disabled \
  -Dharfbuzz:introspection=disabled \
  -Dharfbuzz:freetype=enabled

meson compile -C build
meson install -C build

# Collect every static library the build produced (subprojects may not install theirs).
mkdir -p "$PREFIX/lib"
find build -name '*.a' -exec cp -f {} "$PREFIX/lib/" \;
ls -la "$PREFIX/lib" "$PREFIX/include/ass"
