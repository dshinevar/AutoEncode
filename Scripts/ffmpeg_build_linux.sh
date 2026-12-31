#!/usr/bin/env bash
#
# Builds a CPU-optimized FFmpeg with x264, multi-bit-depth x265, common audio
# codecs, AV1 encoders/decoder, and subtitle rendering. Intended for Debian/Ubuntu.
# Installs verified executables to /usr/local/bin.
#
# Native CPU tuning can make the installed binaries unsuitable for other CPU
# generations. Override BUILD_JOBS to limit parallel compilation if needed.

set -Eeuo pipefail

readonly PREFIX="${FFMPEG_PREFIX:-$HOME/ffmpeg_build_custom}"
readonly SOURCES="${FFMPEG_SOURCES:-$HOME/ffmpeg_sources_custom}"
LOG_HOME="$HOME"
if [[ -n "${SUDO_USER:-}" ]]; then
  sudo_user_home="$(getent passwd "$SUDO_USER" | cut -d: -f6)"
  if [[ -n "$sudo_user_home" ]]; then
    LOG_HOME="$sudo_user_home"
  fi
fi
readonly LOG_FILE="${FFMPEG_BUILD_LOG:-$LOG_HOME/ffmpeg_build_linux.log}"
readonly BUILD_CFLAGS="-O3 -march=native -mtune=native"
readonly BUILD_CXXFLAGS="-O3 -march=native -mtune=native"

if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
  cat <<'USAGE'
Usage: ffmpeg_build_linux.sh [--help]

Builds and installs an optimized FFmpeg and its codec tools on Debian/Ubuntu.
The custom sources and install prefix are separate from ffmpeg_build.sh:
  FFMPEG_PREFIX   install/build prefix (default: ~/ffmpeg_build_custom)
  FFMPEG_SOURCES  source tree (default: ~/ffmpeg_sources_custom)
  BUILD_JOBS      parallel build jobs (default: number of CPU cores)
  FFMPEG_BUILD_LOG log file (default: invoking user's home/ffmpeg_build_linux.log)

Git sources are freshly cloned each run; their prior source/build directories
and local changes are replaced after each successful clone.

Dolby Vision encoding through libx265 requires a compatible Dolby Vision RPU
file and profile. Use FFmpeg's -x265-params option to pass
dolby-vision-profile and dolby-vision-rpu to x265. This build does not provide
Dolby Vision RPU extraction or processing tools.
The installed binaries use native CPU tuning and may not run on older CPUs.
USAGE
  exit 0
fi

if [[ $# -ne 0 ]]; then
  printf 'Unsupported argument: %s\nUse --help for usage.\n' "$1" >&2
  exit 2
fi

if [[ "$(uname -s)" != "Linux" ]]; then
  echo "This build script requires Linux." >&2
  exit 1
fi

if [[ ! -r /etc/os-release ]]; then
  echo "Cannot identify the Linux distribution (/etc/os-release is missing)." >&2
  exit 1
fi

# shellcheck disable=SC1091
source /etc/os-release
case "${ID:-}" in
  debian|ubuntu|linuxmint|pop)
    ;;
  *)
    echo "This script supports Debian/Ubuntu and compatible distributions only." >&2
    exit 1
    ;;
esac

if [[ "$EUID" -ne 0 ]] && ! command -v sudo >/dev/null 2>&1; then
  echo "Run as root or install sudo; package installation and final deployment need elevated privileges." >&2
  exit 1
fi

if [[ "$EUID" -ne 0 ]]; then
  sudo -v
fi

mkdir -p "$(dirname "$LOG_FILE")"
: > "$LOG_FILE"
echo "Build log: $LOG_FILE"
exec > >(tee -a "$LOG_FILE") 2>&1

on_error() {
  local status=$?
  printf '\nERROR: command failed at line %s (exit %s). See %s\n' \
    "${BASH_LINENO[0]:-unknown}" "$status" "$LOG_FILE" >&2
  exit "$status"
}
trap on_error ERR

run_root() {
  if [[ "$EUID" -eq 0 ]]; then
    "$@"
  else
    sudo "$@"
  fi
}

run_build_command() {
  local output_file status diagnostics
  local -a pipeline_status
  output_file="$(mktemp)"
  if "$@" 2>&1 | tee -a "$LOG_FILE" "$output_file" | grep --line-buffered -Eiv 'warning' | grep --line-buffered -Ei 'error:|fatal error|undefined reference|cannot find|no such file|not found|failed|failure|error [0-9]+' >&2; then
    pipeline_status=("${PIPESTATUS[@]}")
  else
    pipeline_status=("${PIPESTATUS[@]}")
  fi
  status="${pipeline_status[0]}"
  if [[ "$status" -eq 0 && "${pipeline_status[1]}" -ne 0 ]]; then
    status="${pipeline_status[1]}"
  fi

  if [[ "$status" -ne 0 ]]; then
    printf '\nBuild command failed:' >&2
    printf ' %q' "$@" >&2
    printf '\n' >&2
    diagnostics="$(grep -Eiv 'warning' "$output_file" | grep -Ei 'error:|fatal error|undefined reference|cannot find|no such file|not found|failed|failure|error [0-9]+' || true)"
    if [[ -z "$diagnostics" ]]; then
      grep -Eiv 'warning' "$output_file" | tail -n 40 >&2 || true
    fi
  fi
  rm -f -- "$output_file"
  return "$status"
}

if [[ -n "${BUILD_JOBS:-}" ]]; then
  JOBS="$BUILD_JOBS"
else
  JOBS="$(nproc)"
fi
if [[ ! "$JOBS" =~ ^[1-9][0-9]*$ ]]; then
  echo "BUILD_JOBS must be a positive integer." >&2
  exit 2
fi

export CFLAGS="${CFLAGS:+$CFLAGS }$BUILD_CFLAGS"
export CXXFLAGS="${CXXFLAGS:+$CXXFLAGS }$BUILD_CXXFLAGS"
export PKG_CONFIG_PATH="$PREFIX/lib/pkgconfig:$PREFIX/lib64/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
export PATH="$PREFIX/bin:$PATH"

clone_source_fresh() {
  local url=$1
  local directory=$2
  local fresh_directory="${directory}.fresh.$$"
  local previous_directory="${directory}.previous.$$"

  if [[ -e "$fresh_directory" || -e "$previous_directory" ]]; then
    echo "Temporary source checkout path already exists; refusing to overwrite it: $directory" >&2
    return 1
  fi

  echo "Cloning a fresh source checkout: $directory"
  if ! git clone --depth 1 "$url" "$fresh_directory"; then
    rm -rf -- "$fresh_directory"
    echo "Fresh clone failed for $url; existing checkout was left untouched." >&2
    return 1
  fi

  if [[ -e "$directory" ]]; then
    if ! mv -- "$directory" "$previous_directory"; then
      rm -rf -- "$fresh_directory"
      echo "Could not move existing source checkout aside: $directory" >&2
      return 1
    fi
  fi

  if ! mv -- "$fresh_directory" "$directory"; then
    if [[ -e "$previous_directory" ]]; then
      mv -- "$previous_directory" "$directory"
    fi
    rm -rf -- "$fresh_directory"
    echo "Could not install fresh source checkout: $directory" >&2
    return 1
  fi

  if [[ -e "$previous_directory" ]]; then
    rm -rf -- "$previous_directory"
  fi
}

install_dependencies() {
  echo "==> Installing Debian/Ubuntu build dependencies"
  run_root apt-get update -qq
  run_root apt-get install -y \
    autoconf \
    automake \
    build-essential \
    cmake \
    git \
    libass-dev \
    libfontconfig1-dev \
    libfreetype6-dev \
    libfribidi-dev \
    libgnutls28-dev \
    libharfbuzz-dev \
    libnuma-dev \
    libtool \
    libxcb-shape0-dev \
    libxcb-shm0-dev \
    libxcb-xfixes0-dev \
    libxcb1-dev \
    libsdl2-dev \
    libunistring-dev \
    meson \
    nasm \
    ninja-build \
    pkg-config \
    texinfo \
    wget \
    yasm \
    zlib1g-dev
}

build_nasm() (
  echo "==> Building NASM"
  local archive="$SOURCES/nasm-2.16.03.tar.bz2"
  local source="$SOURCES/nasm-2.16.03"
  if [[ ! -d "$source" ]]; then
    wget -q -O "$archive" https://www.nasm.us/pub/nasm/releasebuilds/2.16.03/nasm-2.16.03.tar.bz2
    tar -xjf "$archive" -C "$SOURCES"
  fi
  cd "$source"
  ./autogen.sh
  ./configure --prefix="$PREFIX" --bindir="$PREFIX/bin"
  run_build_command make -j"$JOBS"
  make install
)

build_x264() (
  echo "==> Building x264"
  clone_source_fresh https://code.videolan.org/videolan/x264.git "$SOURCES/x264"
  cd "$SOURCES/x264"
  ./configure \
    --prefix="$PREFIX" \
    --bindir="$PREFIX/bin" \
    --enable-static \
    --enable-pic \
    --enable-lto
  run_build_command make -j"$JOBS"
  make install
)

build_x265() (
  echo "==> Building x265 with 8-, 10-, and 12-bit support"
  clone_source_fresh https://bitbucket.org/multicoreware/x265_git.git "$SOURCES/x265_git"

  local build_root="$SOURCES/x265_git/build/linux"
  local x265_cxxflags="$BUILD_CXXFLAGS -include cstdint"
  mkdir -p "$build_root"/{8bit,10bit,12bit}
  cd "$build_root"

  (
    cd 12bit
    cmake ../../../source \
      -DCMAKE_BUILD_TYPE=Release \
      -DCMAKE_C_FLAGS="$BUILD_CFLAGS" \
      -DCMAKE_CXX_FLAGS="$x265_cxxflags" \
      -DCMAKE_INSTALL_PREFIX="$PREFIX" \
      -DHIGH_BIT_DEPTH=ON \
      -DMAIN12=ON \
      -DENABLE_HDR10_PLUS=ON \
      -DEXPORT_C_API=OFF \
      -DENABLE_SHARED=OFF \
      -DENABLE_CLI=OFF
    run_build_command cmake --build . --parallel "$JOBS"
  )

  (
    cd 10bit
    cmake ../../../source \
      -DCMAKE_BUILD_TYPE=Release \
      -DCMAKE_C_FLAGS="$BUILD_CFLAGS" \
      -DCMAKE_CXX_FLAGS="$x265_cxxflags" \
      -DCMAKE_INSTALL_PREFIX="$PREFIX" \
      -DHIGH_BIT_DEPTH=ON \
      -DENABLE_HDR10_PLUS=ON \
      -DEXPORT_C_API=OFF \
      -DENABLE_SHARED=OFF \
      -DENABLE_CLI=OFF
    run_build_command cmake --build . --parallel "$JOBS"
  )

  (
    cd 8bit
    ln -sfn ../10bit/libx265.a libx265_main10.a
    ln -sfn ../12bit/libx265.a libx265_main12.a
    cmake ../../../source \
      -DCMAKE_BUILD_TYPE=Release \
      -DCMAKE_C_FLAGS="$BUILD_CFLAGS" \
      -DCMAKE_CXX_FLAGS="$x265_cxxflags" \
      -DCMAKE_INSTALL_PREFIX="$PREFIX" \
      -DENABLE_HDR10_PLUS=ON \
      -DENABLE_SHARED=OFF \
      -DENABLE_CLI=ON \
      "-DEXTRA_LIB=x265_main10.a;x265_main12.a" \
      -DEXTRA_LINK_FLAGS=-L. \
      -DLINKED_10BIT=ON \
      -DLINKED_12BIT=ON
    run_build_command cmake --build . --parallel "$JOBS"

    mv libx265.a libx265_main.a
    rm -f libx265.a
    ar -M <<'AR_CMDS'
CREATE libx265.a
ADDLIB libx265_main.a
ADDLIB libx265_main10.a
ADDLIB libx265_main12.a
SAVE
END
AR_CMDS
    ranlib libx265.a
    cmake --install .
  )

  local pkgconfig_dir="$PREFIX/lib/pkgconfig"
  local x265_pc="$pkgconfig_dir/x265.pc"
  mkdir -p "$pkgconfig_dir"
  if [[ ! -s "$x265_pc" ]]; then
    cat > "$x265_pc" <<PC_FILE
prefix=$PREFIX
exec_prefix=\${prefix}
libdir=\${exec_prefix}/lib
includedir=\${prefix}/include

Name: x265
Description: H.265/HEVC video encoder
Version: 0.0
Libs: -L\${libdir} -lx265
Libs.private: -lstdc++ -lm -lnuma -ldl
Cflags: -I\${includedir}
PC_FILE
  fi

  if ! pkg-config --exists x265; then
    echo "x265 was built, but pkg-config cannot find $x265_pc." >&2
    return 1
  fi
  echo "x265 pkg-config metadata: $(pkg-config --modversion x265) ($(pkg-config --static --libs x265))"
)

build_lame() (
  echo "==> Building LAME"
  local archive="$SOURCES/lame-3.100.tar.gz"
  local source="$SOURCES/lame-3.100"
  if [[ ! -d "$source" ]]; then
    wget -q -O "$archive" https://downloads.sourceforge.net/project/lame/lame/3.100/lame-3.100.tar.gz
    tar -xzf "$archive" -C "$SOURCES"
  fi
  cd "$source"
  ./configure \
    --prefix="$PREFIX" \
    --bindir="$PREFIX/bin" \
    --disable-shared \
    --enable-nasm
  run_build_command make -j"$JOBS"
  make install
)

build_opus() (
  echo "==> Building Opus"
  clone_source_fresh https://github.com/xiph/opus.git "$SOURCES/opus"
  cd "$SOURCES/opus"
  ./autogen.sh
  ./configure \
    --prefix="$PREFIX" \
    --disable-shared \
    --enable-static
  run_build_command make -j"$JOBS"
  make install
)

build_libaom() (
  echo "==> Building libaom"
  clone_source_fresh https://aomedia.googlesource.com/aom "$SOURCES/aom"
  cmake -S "$SOURCES/aom" -B "$SOURCES/aom/build-custom" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_C_FLAGS="$BUILD_CFLAGS" \
    -DCMAKE_CXX_FLAGS="$BUILD_CXXFLAGS" \
    -DCMAKE_INSTALL_PREFIX="$PREFIX" \
    -DBUILD_SHARED_LIBS=OFF \
    -DENABLE_NASM=ON \
    -DENABLE_TESTS=OFF \
    -DENABLE_TOOLS=OFF
  run_build_command cmake --build "$SOURCES/aom/build-custom" --parallel "$JOBS"
  cmake --install "$SOURCES/aom/build-custom"
)

build_svtav1() (
  echo "==> Building SVT-AV1"
  clone_source_fresh https://gitlab.com/AOMediaCodec/SVT-AV1.git "$SOURCES/SVT-AV1"
  cmake -S "$SOURCES/SVT-AV1" -B "$SOURCES/SVT-AV1/build-custom" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_C_FLAGS="$BUILD_CFLAGS" \
    -DCMAKE_CXX_FLAGS="$BUILD_CXXFLAGS" \
    -DCMAKE_INSTALL_PREFIX="$PREFIX" \
    -DBUILD_SHARED_LIBS=OFF \
    -DBUILD_TESTING=OFF \
    -DBUILD_DEC=OFF
  run_build_command cmake --build "$SOURCES/SVT-AV1/build-custom" --parallel "$JOBS"
  cmake --install "$SOURCES/SVT-AV1/build-custom"
)

build_libvpx() (
  echo "==> Building libvpx with high-bit-depth VP9 support"
  clone_source_fresh https://chromium.googlesource.com/webm/libvpx.git "$SOURCES/libvpx"
  cd "$SOURCES/libvpx"
  ./configure \
    --prefix="$PREFIX" \
    --disable-examples \
    --disable-shared \
    --disable-unit-tests \
    --enable-pic \
    --enable-static \
    --enable-vp9-highbitdepth \
    --as=yasm
  run_build_command make -j"$JOBS"
  make install
)

build_dav1d() (
  echo "==> Building dav1d"
  clone_source_fresh https://code.videolan.org/videolan/dav1d.git "$SOURCES/dav1d"
  local source_dir="$SOURCES/dav1d"
  local build_dir="$source_dir/build-custom"
  if [[ ! -f "$source_dir/meson.build" ]]; then
    echo "dav1d source checkout is missing $source_dir/meson.build." >&2
    return 1
  fi

  if [[ -e "$build_dir" ]]; then
    echo "Recreating dav1d build directory: $build_dir"
    rm -rf -- "$build_dir"
  fi
  meson setup "$build_dir" "$source_dir" \
    --buildtype=release \
    --default-library=static \
    --prefix="$PREFIX" \
    --libdir=lib \
    -Denable_tools=false \
    -Denable_tests=false \
    -Denable_examples=false
  run_build_command ninja -C "$build_dir"
  ninja -C "$build_dir" install
)

build_ffmpeg() (
  echo "==> Building FFmpeg"
  clone_source_fresh https://github.com/FFmpeg/FFmpeg.git "$SOURCES/ffmpeg"
  cd "$SOURCES/ffmpeg"
  if ! pkg-config --exists x265; then
    echo "FFmpeg configuration requires x265 via pkg-config; x265.pc is not resolvable." >&2
    return 1
  fi
  ./configure \
    --prefix="$PREFIX" \
    --bindir="$PREFIX/bin" \
    --pkg-config-flags="--static" \
    --extra-cflags="-I$PREFIX/include $BUILD_CFLAGS" \
    --extra-ldflags="-L$PREFIX/lib" \
    --extra-libs="-lpthread -lm" \
    --ld="g++" \
    --enable-gpl \
    --enable-lto \
    --enable-gnutls \
    --enable-libass \
    --enable-libfontconfig \
    --enable-libfreetype \
    --enable-libfribidi \
    --enable-libharfbuzz \
    --enable-libmp3lame \
    --enable-libopus \
    --enable-libaom \
    --enable-libsvtav1 \
    --enable-libvpx \
    --enable-libdav1d \
    --enable-libx264 \
    --enable-libx265 \
    --enable-libxcb \
    --enable-libxcb-shm \
    --enable-libxcb-xfixes \
    --enable-libxcb-shape \
    --enable-sdl2 \
    --enable-pthreads
  run_build_command make -j"$JOBS"
  make install
)

verify_and_install() {
  local ffmpeg="$PREFIX/bin/ffmpeg"
  local ffprobe="$PREFIX/bin/ffprobe"
  local encoder_list="$SOURCES/ffmpeg-encoders.txt"
  local decoder_list="$SOURCES/ffmpeg-decoders.txt"
  local x265_encoder_help="$SOURCES/ffmpeg-libx265-help.txt"
  local x265_help="$SOURCES/x265-fullhelp.txt"
  local x265_help_status=0
  local encoder
  local required_files=(
    "$ffmpeg"
    "$ffprobe"
    "$PREFIX/bin/x264"
    "$PREFIX/bin/x265"
    "$PREFIX/bin/lame"
  )

  echo "==> Verifying requested encoders, decoder, and Dolby Vision hooks"
  "$ffmpeg" -hide_banner -encoders > "$encoder_list" 2>&1
  "$ffmpeg" -hide_banner -decoders > "$decoder_list" 2>&1
  "$ffmpeg" -hide_banner -h encoder=libx265 > "$x265_encoder_help" 2>&1
  if "$PREFIX/bin/x265" --fullhelp > "$x265_help" 2>&1; then
    :
  else
    x265_help_status=$?
    if [[ ! -s "$x265_help" ]]; then
      echo "x265 --fullhelp exited with status $x265_help_status and produced no help output." >&2
      return "$x265_help_status"
    fi
    echo "x265 --fullhelp returned status $x265_help_status; validating its captured output."
  fi

  for encoder in libx264 libx265 libmp3lame libopus libaom-av1 libsvtav1 libvpx libvpx-vp9; do
    if ! grep -Eq "[[:space:]]${encoder}([[:space:]]|$)" "$encoder_list"; then
      echo "Required FFmpeg encoder is missing: $encoder" >&2
      return 1
    fi
  done
  if ! grep -Eq '[[:space:]]libdav1d([[:space:]]|$)' "$decoder_list"; then
    echo "Required FFmpeg AV1 decoder is missing: libdav1d" >&2
    return 1
  fi
  if ! grep -q -- '--dolby-vision-profile' "$x265_help" ||
     ! grep -q -- '--dolby-vision-rpu' "$x265_help"; then
    echo "This x265 build does not expose Dolby Vision profile/RPU options." >&2
    return 1
  fi
  if ! grep -q 'x265-params' "$x265_encoder_help"; then
    echo "FFmpeg's libx265 encoder does not expose x265 parameter forwarding." >&2
    return 1
  fi
  for pixel_format in yuv420p10le yuv420p12le; do
    if ! grep -q "$pixel_format" "$x265_encoder_help"; then
      echo "The FFmpeg libx265 encoder is missing $pixel_format support." >&2
      return 1
    fi
  done

  for file in "${required_files[@]}"; do
    if [[ ! -x "$file" ]]; then
      echo "Expected executable is missing: $file" >&2
      return 1
    fi
  done

  echo "==> Installing verified executables into /usr/local/bin"
  for file in "${required_files[@]}"; do
    run_root install -m 0755 "$file" /usr/local/bin/
  done
  if [[ -x "$PREFIX/bin/ffplay" ]]; then
    run_root install -m 0755 "$PREFIX/bin/ffplay" /usr/local/bin/ffplay
  fi
  hash -r
  echo "Build and installation completed. Log: $LOG_FILE"
}

main() {
  mkdir -p "$PREFIX" "$SOURCES"
  install_dependencies
  build_nasm
  build_x264
  build_x265
  build_lame
  build_opus
  build_libaom
  build_svtav1
  build_libvpx
  build_dav1d
  build_ffmpeg
  verify_and_install
}

main "$@"
