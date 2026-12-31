[CmdletBinding()]
param(
	[switch]$Help
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:BuildCFlags = (($env:CFLAGS, '-O3 -march=native -mtune=native') | Where-Object { $_ }) -join ' '
$script:BuildCxxFlags = (($env:CXXFLAGS, '-O3 -march=native -mtune=native') | Where-Object { $_ }) -join ' '
$script:Prefix = [IO.Path]::GetFullPath($(if ($env:FFMPEG_PREFIX) { $env:FFMPEG_PREFIX } else { Join-Path $HOME 'ffmpeg_build_windows' }))
$script:Sources = [IO.Path]::GetFullPath($(if ($env:FFMPEG_SOURCES) { $env:FFMPEG_SOURCES } else { Join-Path $HOME 'ffmpeg_sources_windows' }))
$script:LogFile = [IO.Path]::GetFullPath($(if ($env:FFMPEG_BUILD_LOG) { $env:FFMPEG_BUILD_LOG } else { Join-Path $HOME 'ffmpeg_build_windows.log' }))
$script:Jobs = if ($env:BUILD_JOBS) { $env:BUILD_JOBS } else { [Environment]::ProcessorCount }
$script:MsysRoot = $null
$script:Bash = $null

function Show-Usage {
	@'
Usage: .\ffmpeg_build_windows.ps1 [-Help]

Builds and installs an optimized FFmpeg and its codec tools on Windows using
MSYS2 UCRT64, MinGW-w64, CMake, Meson, and Ninja. It builds x264, multi-bit-depth
x265 (8/10/12-bit), LAME, Opus, libaom, SVT-AV1, libvpx, dav1d, and FFmpeg.

Environment variables:
  MSYS2_ROOT       MSYS2 installation (default: C:\msys64)
  FFMPEG_PREFIX    install/build prefix (default: ~/ffmpeg_build_windows)
  FFMPEG_SOURCES   source tree (default: ~/ffmpeg_sources_windows)
  BUILD_JOBS       parallel build jobs (default: processor count)
  FFMPEG_BUILD_LOG log file (default: ~/ffmpeg_build_windows.log)

Git sources are freshly cloned on each run; the previous source/build directory
is replaced only after its fresh clone succeeds. The log is cleared on each run.
Binaries and their required MinGW runtime DLLs are installed into
FFMPEG_PREFIX\bin. Native CPU tuning can make them unsuitable for other CPU
generations.

Dolby Vision encoding through libx265 requires a compatible Dolby Vision RPU
file and profile. Use FFmpeg's -x265-params option to pass
dolby-vision-profile and dolby-vision-rpu to x265. This build does not provide
Dolby Vision RPU extraction or processing tools. XCB/X11 capture support is
Linux-specific and is not enabled in this Windows build.
'@
}

function Write-Status {
	param([Parameter(Mandatory)][string]$Message)
	Write-Host $Message
	[IO.File]::AppendAllText($script:LogFile, $Message + [Environment]::NewLine)
}

function Add-LogFile {
	param([Parameter(Mandatory)][string]$Path)
	$inputStream = [IO.File]::OpenRead($Path)
	try {
		$outputStream = [IO.File]::Open($script:LogFile, [IO.FileMode]::Append, [IO.FileAccess]::Write, [IO.FileShare]::Read)
		try {
			$inputStream.CopyTo($outputStream)
			$outputStream.Flush()
		}
		finally {
			$outputStream.Dispose()
		}
	}
	finally {
		$inputStream.Dispose()
	}
}

function ConvertTo-MsysPath {
	param([Parameter(Mandatory)][string]$Path)
	$fullPath = [IO.Path]::GetFullPath($Path)
	if ($fullPath -notmatch '^([A-Za-z]):\\(.*)$') {
		throw "MSYS2 requires a drive-letter path; unsupported path: $fullPath"
	}
	$drive = $Matches[1].ToLowerInvariant()
	$remainder = $Matches[2] -replace '\\', '/'
	return "/$drive/$remainder"
}

function ConvertTo-BashLiteral {
	param([Parameter(Mandatory)][string]$Value)
	return "'" + $Value.Replace("'", "'" + '"' + "'" + '"' + "'") + "'"
}

function Get-ErrorLines {
	param([Parameter(Mandatory)][string]$Path)
	$patterns = 'error:|fatal error|undefined reference|cannot find|no such file|not found|failed|failure|error [0-9]+'
	return @(Select-String -Path $Path -Pattern $patterns -CaseSensitive:$false | Where-Object { $_.Line -notmatch '(?i)warning' } | ForEach-Object { $_.Line } | Select-Object -Unique)
}

function Invoke-MsysCommand {
	param(
		[Parameter(Mandatory)][string]$Command,
		[Parameter(Mandatory)][string]$Description
	)

	Write-Status "==> $Description"
	$capture = [IO.Path]::GetTempFileName()
	$environment = "export PATH='/ucrt64/bin:/usr/bin:'`$PATH; " +
		"export CFLAGS=$(ConvertTo-BashLiteral $script:BuildCFlags); " +
		"export CXXFLAGS=$(ConvertTo-BashLiteral $script:BuildCxxFlags); " +
		"export PKG_CONFIG_PATH=$(ConvertTo-BashLiteral ($script:PrefixMsys + '/lib/pkgconfig:' + $script:PrefixMsys + '/lib64/pkgconfig')):`$PKG_CONFIG_PATH; " +
		"export PREFIX=$(ConvertTo-BashLiteral $script:PrefixMsys); " +
		"export JOBS=$(ConvertTo-BashLiteral ([string]$script:Jobs)); "
	$fullCommand = "set -Eeuo pipefail; $environment $Command"

	try {
		& $script:Bash -lc $fullCommand > $capture 2>&1
		$status = $LASTEXITCODE
		Add-LogFile -Path $capture

		if ($status -eq 0) {
			Write-Host '    done'
			return
		}

		Write-Host "ERROR: $Description failed (exit $status)." -ForegroundColor Red
		$diagnostics = Get-ErrorLines -Path $capture
		if ($diagnostics.Count -gt 0) {
			$diagnostics | ForEach-Object { Write-Host $_ -ForegroundColor Red }
		}
		else {
			Get-Content -Path $capture | Where-Object { $_ -notmatch '(?i)warning' } | Select-Object -Last 40 | ForEach-Object { Write-Host $_ -ForegroundColor Red }
		}
		Write-Host "See build log: $script:LogFile"
		throw "$Description failed with exit code $status."
	}
	finally {
		Remove-Item -LiteralPath $capture -Force -ErrorAction SilentlyContinue
	}
}

function Find-Msys2 {
	$roots = @()
	if ($env:MSYS2_ROOT) { $roots += $env:MSYS2_ROOT }
	$roots += 'C:\msys64', 'C:\tools\msys64', (Join-Path $HOME 'msys64')
	foreach ($root in ($roots | Select-Object -Unique)) {
		$bash = Join-Path $root 'usr\bin\bash.exe'
		$gcc = Join-Path $root 'ucrt64\bin\gcc.exe'
		if ((Test-Path -LiteralPath $bash -PathType Leaf) -and (Test-Path -LiteralPath $gcc -PathType Leaf)) {
			$script:MsysRoot = [IO.Path]::GetFullPath($root)
			$script:Bash = $bash
			return
		}
	}
	throw 'MSYS2 UCRT64 was not found. Install MSYS2 from https://www.msys2.org/ or set MSYS2_ROOT to its installation directory.'
}

function Install-BuildDependencies {
	$packages = @(
		'base-devel',
		'git',
		'mingw-w64-ucrt-x86_64-toolchain',
		'mingw-w64-ucrt-x86_64-cmake',
		'mingw-w64-ucrt-x86_64-meson',
		'mingw-w64-ucrt-x86_64-ninja',
		'mingw-w64-ucrt-x86_64-nasm',
		'mingw-w64-ucrt-x86_64-yasm',
		'mingw-w64-ucrt-x86_64-pkgconf',
		'mingw-w64-ucrt-x86_64-libass',
		'mingw-w64-ucrt-x86_64-fontconfig',
		'mingw-w64-ucrt-x86_64-freetype',
		'mingw-w64-ucrt-x86_64-fribidi',
		'mingw-w64-ucrt-x86_64-gnutls',
		'mingw-w64-ucrt-x86_64-harfbuzz',
		'mingw-w64-ucrt-x86_64-libunistring',
		'mingw-w64-ucrt-x86_64-sdl2',
		'mingw-w64-ucrt-x86_64-zlib'
	)
	Invoke-MsysCommand -Command 'pacman -Syu --noconfirm' -Description 'Updating MSYS2 package databases and base packages'
	$quotedPackages = ($packages | ForEach-Object { ConvertTo-BashLiteral $_ }) -join ' '
	Invoke-MsysCommand -Command "pacman -S --needed --noconfirm $quotedPackages" -Description 'Installing Windows build dependencies'
}

function Invoke-FreshClone {
	param(
		[Parameter(Mandatory)][string]$Url,
		[Parameter(Mandatory)][string]$Directory
	)
	$directoryMsys = ConvertTo-MsysPath $Directory
	$urlLiteral = ConvertTo-BashLiteral $Url
	$directoryLiteral = ConvertTo-BashLiteral $directoryMsys
	$command = @"
url=$urlLiteral
 directory=$directoryLiteral
 fresh="`$directory.fresh.`$PPID"
 previous="`$directory.previous.`$PPID"
 if [[ -e "`$fresh" || -e "`$previous" ]]; then
   echo "Temporary source checkout path already exists; refusing to overwrite: `$directory" >&2
   exit 1
 fi
 if ! git clone --depth 1 "`$url" "`$fresh"; then
   rm -rf -- "`$fresh"
   echo "Fresh clone failed for `$url; existing checkout was left untouched." >&2
   exit 1
 fi
 if [[ -e "`$directory" ]]; then
   mv -- "`$directory" "`$previous"
 fi
 if ! mv -- "`$fresh" "`$directory"; then
   if [[ -e "`$previous" ]]; then mv -- "`$previous" "`$directory"; fi
   rm -rf -- "`$fresh"
   echo "Could not install fresh source checkout: `$directory" >&2
   exit 1
 fi
 if [[ -e "`$previous" ]]; then rm -rf -- "`$previous"; fi
"@
	Invoke-MsysCommand -Command $command -Description "Fetching fresh source: $Url"
}

function Build-Nasm {
	Write-Status '==> NASM is provided by the MSYS2 UCRT64 dependency package'
}

function Build-X264 {
	$source = ConvertTo-MsysPath (Join-Path $script:Sources 'x264')
	Invoke-FreshClone -Url 'https://code.videolan.org/videolan/x264.git' -Directory (Join-Path $script:Sources 'x264')
	$sourceLiteral = ConvertTo-BashLiteral $source
	$command = @"
cd $sourceLiteral
./configure --prefix=`$PREFIX --bindir="`$PREFIX/bin" --enable-static --enable-pic --enable-lto
make -j"`$JOBS"
make install
"@
	Invoke-MsysCommand -Command $command -Description 'Building and installing x264'
}

function Build-X265 {
	$source = ConvertTo-MsysPath (Join-Path $script:Sources 'x265_git')
	$build = "$source/build/windows"
	$sourceLiteral = ConvertTo-BashLiteral $source
	$buildLiteral = ConvertTo-BashLiteral $build
	Invoke-FreshClone -Url 'https://bitbucket.org/multicoreware/x265_git.git' -Directory (Join-Path $script:Sources 'x265_git')
	$command = @"
source=$sourceLiteral
build=$buildLiteral
mkdir -p "`$build"/{8bit,10bit,12bit}
cd "`$build/12bit"
cmake "`$source/source" -G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_C_FLAGS="$script:BuildCFlags" -DCMAKE_CXX_FLAGS="$script:BuildCxxFlags -include cstdint" -DCMAKE_INSTALL_PREFIX="`$script:Prefix" -DHIGH_BIT_DEPTH=ON -DMAIN12=ON -DENABLE_HDR10_PLUS=ON -DEXPORT_C_API=OFF -DENABLE_SHARED=OFF -DENABLE_CLI=OFF
cmake --build . --parallel "`$JOBS"
cd "`$build/10bit"
cmake "`$source/source" -G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_C_FLAGS="$script:BuildCFlags" -DCMAKE_CXX_FLAGS="$script:BuildCxxFlags -include cstdint" -DCMAKE_INSTALL_PREFIX="`$script:Prefix" -DHIGH_BIT_DEPTH=ON -DENABLE_HDR10_PLUS=ON -DEXPORT_C_API=OFF -DENABLE_SHARED=OFF -DENABLE_CLI=OFF
cmake --build . --parallel "`$JOBS"
cd "`$build/8bit"
ln -sfn ../10bit/libx265.a libx265_main10.a
ln -sfn ../12bit/libx265.a libx265_main12.a
cmake "`$source/source" -G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_C_FLAGS="$script:BuildCFlags" -DCMAKE_CXX_FLAGS="$script:BuildCxxFlags -include cstdint" -DCMAKE_INSTALL_PREFIX="`$script:Prefix" -DENABLE_HDR10_PLUS=ON -DENABLE_SHARED=OFF -DENABLE_CLI=ON "-DEXTRA_LIB=x265_main10.a;x265_main12.a" -DEXTRA_LINK_FLAGS=-L. -DLINKED_10BIT=ON -DLINKED_12BIT=ON
cmake --build . --parallel "`$JOBS"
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
mkdir -p "`$PREFIX/lib/pkgconfig"
cat > "`$PREFIX/lib/pkgconfig/x265.pc" <<PC_FILE
prefix=`$PREFIX
exec_prefix=\`${prefix}
libdir=\`${exec_prefix}/lib
includedir=\`${prefix}/include

Name: x265
Description: H.265/HEVC video encoder
Version: 0.0
Libs: -L\`${libdir} -lx265
Libs.private: -lstdc++ -lm
Cflags: -I\`${includedir}
PC_FILE
"@
	Invoke-MsysCommand -Command $command -Description 'Building x265 with 8-, 10-, and 12-bit support'
}

function Build-Lame {
	$archive = Join-Path $script:Sources 'lame-3.100.tar.gz'
	$source = Join-Path $script:Sources 'lame-3.100'
	if (-not (Test-Path -LiteralPath $source)) {
		Invoke-WebRequest -Uri 'https://downloads.sourceforge.net/project/lame/lame/3.100/lame-3.100.tar.gz' -OutFile $archive
		$archiveMsys = ConvertTo-MsysPath $archive
		$sourcesMsys = ConvertTo-MsysPath $script:Sources
		Invoke-MsysCommand -Command "tar -xzf '$(ConvertTo-BashLiteral $archiveMsys)' -C '$(ConvertTo-BashLiteral $sourcesMsys)'" -Description 'Extracting LAME source'
	}
	$sourceMsys = ConvertTo-MsysPath $source
	$command = @"
cd '$(ConvertTo-BashLiteral $sourceMsys)'
./configure --prefix=`$PREFIX --bindir="`$PREFIX/bin" --disable-shared --enable-nasm
make -j"`$JOBS"
make install
"@
	Invoke-MsysCommand -Command $command -Description 'Building and installing LAME'
}

function Build-Opus {
	$directory = Join-Path $script:Sources 'opus'
	$source = ConvertTo-MsysPath $directory
	Invoke-FreshClone -Url 'https://github.com/xiph/opus.git' -Directory $directory
	$command = @"
cd '$(ConvertTo-BashLiteral $source)'
./autogen.sh
./configure --prefix=`$PREFIX --disable-shared --enable-static
make -j"`$JOBS"
make install
"@
	Invoke-MsysCommand -Command $command -Description 'Building and installing Opus'
}

function Build-Libaom {
	$directory = Join-Path $script:Sources 'aom'
	$source = ConvertTo-MsysPath $directory
	Invoke-FreshClone -Url 'https://aomedia.googlesource.com/aom' -Directory $directory
	$command = @"
cmake -S '$(ConvertTo-BashLiteral $source)' -B '$(ConvertTo-BashLiteral "$source/build-custom")' -G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_C_FLAGS="$script:BuildCFlags" -DCMAKE_CXX_FLAGS="$script:BuildCxxFlags" -DCMAKE_INSTALL_PREFIX="`$script:Prefix" -DBUILD_SHARED_LIBS=OFF -DENABLE_NASM=ON -DENABLE_TESTS=OFF -DENABLE_TOOLS=OFF
cmake --build '$(ConvertTo-BashLiteral "$source/build-custom")' --parallel "`$JOBS"
cmake --install '$(ConvertTo-BashLiteral "$source/build-custom")'
"@
	Invoke-MsysCommand -Command $command -Description 'Building and installing libaom'
}

function Build-Svtav1 {
	$directory = Join-Path $script:Sources 'SVT-AV1'
	$source = ConvertTo-MsysPath $directory
	Invoke-FreshClone -Url 'https://gitlab.com/AOMediaCodec/SVT-AV1.git' -Directory $directory
	$build = "$source/build-custom"
	$command = @"
cmake -S '$(ConvertTo-BashLiteral $source)' -B '$(ConvertTo-BashLiteral $build)' -G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_C_FLAGS="$script:BuildCFlags" -DCMAKE_CXX_FLAGS="$script:BuildCxxFlags" -DCMAKE_INSTALL_PREFIX="`$script:Prefix" -DBUILD_SHARED_LIBS=OFF -DBUILD_TESTING=OFF -DBUILD_DEC=OFF
cmake --build '$(ConvertTo-BashLiteral $build)' --parallel "`$JOBS"
cmake --install '$(ConvertTo-BashLiteral $build)'
"@
	Invoke-MsysCommand -Command $command -Description 'Building and installing SVT-AV1'
}

function Build-Libvpx {
	$directory = Join-Path $script:Sources 'libvpx'
	$source = ConvertTo-MsysPath $directory
	Invoke-FreshClone -Url 'https://chromium.googlesource.com/webm/libvpx.git' -Directory $directory
	$command = @"
cd '$(ConvertTo-BashLiteral $source)'
./configure --prefix=`$PREFIX --disable-examples --disable-shared --disable-unit-tests --enable-pic --enable-static --enable-vp9-highbitdepth --as=yasm
make -j"`$JOBS"
make install
"@
	Invoke-MsysCommand -Command $command -Description 'Building libvpx with high-bit-depth VP9 support'
}

function Build-Dav1d {
	$directory = Join-Path $script:Sources 'dav1d'
	$source = ConvertTo-MsysPath $directory
	Invoke-FreshClone -Url 'https://code.videolan.org/videolan/dav1d.git' -Directory $directory
	$build = "$source/build-custom"
	$command = @"
if [[ ! -f '$(ConvertTo-BashLiteral "$source/meson.build")' ]]; then echo 'dav1d source checkout is missing meson.build.' >&2; exit 1; fi
meson setup '$(ConvertTo-BashLiteral $build)' '$(ConvertTo-BashLiteral $source)' --buildtype=release --default-library=static --prefix="`$PREFIX" --libdir=lib -Denable_tools=false -Denable_tests=false -Denable_examples=false
ninja -C '$(ConvertTo-BashLiteral $build)'
ninja -C '$(ConvertTo-BashLiteral $build)' install
"@
	Invoke-MsysCommand -Command $command -Description 'Building and installing dav1d'
}

function Build-Ffmpeg {
	$directory = Join-Path $script:Sources 'ffmpeg'
	$source = ConvertTo-MsysPath $directory
	Invoke-FreshClone -Url 'https://github.com/FFmpeg/FFmpeg.git' -Directory $directory
	$command = @"
cd '$(ConvertTo-BashLiteral $source)'
pkg-config --exists x265 || { echo 'FFmpeg configuration requires x265 via pkg-config; x265.pc is not resolvable.' >&2; exit 1; }
./configure --prefix="`$PREFIX" --bindir="`$PREFIX/bin" --pkg-config-flags=--static --extra-cflags="-I`$PREFIX/include $script:BuildCFlags" --extra-ldflags="-L`$PREFIX/lib" --extra-libs="-lm" --ld=g++ --enable-gpl --enable-lto --enable-gnutls --enable-libass --enable-libfontconfig --enable-libfreetype --enable-libfribidi --enable-libharfbuzz --enable-libmp3lame --enable-libopus --enable-libaom --enable-libsvtav1 --enable-libvpx --enable-libdav1d --enable-libx264 --enable-libx265 --enable-sdl2 --enable-w32threads
make -j"`$JOBS"
make install
"@
	Invoke-MsysCommand -Command $command -Description 'Building and installing FFmpeg'
}

function Copy-RuntimeDependencies {
	$command = @'
prefix=__PREFIX__
msys_bin=/ucrt64/bin
destination="$prefix/bin"
queue=("$destination/ffmpeg.exe" "$destination/ffprobe.exe" "$destination/x264.exe" "$destination/x265.exe" "$destination/lame.exe")
if [[ -f "$destination/ffplay.exe" ]]; then queue+=("$destination/ffplay.exe"); fi
declare -A visited=()
index=0
while [[ "$index" -lt "${#queue[@]}" ]]; do
  binary="${queue[$index]}"
  index=$((index + 1))
  while IFS= read -r dll; do
	[[ -n "$dll" ]] || continue
	lower="${dll,,}"
	[[ -z "${visited[$lower]:-}" ]] || continue
	visited["$lower"]=1
	case "$lower" in
	  api-ms-win-*|ext-ms-win-*|kernel32.dll|user32.dll|advapi32.dll|gdi32.dll|gdi32full.dll|shell32.dll|ole32.dll|oleaut32.dll|uuid.dll|ws2_32.dll|winmm.dll|comdlg32.dll|winspool.drv|imm32.dll|setupapi.dll|version.dll|shlwapi.dll|bcrypt.dll|crypt32.dll|secur32.dll|iphlpapi.dll|dnsapi.dll|ntdll.dll|rpcrt4.dll|cfgmgr32.dll|powrprof.dll|userenv.dll|psapi.dll|mswsock.dll|wldap32.dll|normaliz.dll|wintrust.dll|ucrtbase.dll|msvcrt.dll)
		continue
		;;
	esac
	dependency="$(find "$destination" -maxdepth 1 -type f -iname "$dll" -print -quit)"
	if [[ -z "$dependency" ]]; then
	  dependency="$(find "$msys_bin" -maxdepth 1 -type f -iname "$dll" -print -quit)"
	  if [[ -z "$dependency" ]]; then
		echo "Could not locate runtime dependency: $dll" >&2
		exit 1
	  fi
	  cp -n "$dependency" "$destination/$dll"
	fi
	queue+=("$dependency")
  done < <(objdump -p "$binary" | sed -n 's/^[[:space:]]*DLL Name: //p')
done
'@
	$command = $command.Replace('__PREFIX__', (ConvertTo-BashLiteral $script:PrefixMsys))
	Invoke-MsysCommand -Command $command -Description 'Bundling required Windows runtime DLLs beside the executables'
}

function Verify-AndReport {
	$bin = Join-Path $script:Prefix 'bin'
	$ffmpeg = Join-Path $bin 'ffmpeg.exe'
	$ffprobe = Join-Path $bin 'ffprobe.exe'
	$x264 = Join-Path $bin 'x264.exe'
	$x265 = Join-Path $bin 'x265.exe'
	$lame = Join-Path $bin 'lame.exe'
	$encoderList = Join-Path $script:Sources 'ffmpeg-encoders.txt'
	$decoderList = Join-Path $script:Sources 'ffmpeg-decoders.txt'
	$x265EncoderHelp = Join-Path $script:Sources 'ffmpeg-libx265-help.txt'
	$x265Help = Join-Path	$script:Sources 'x265-fullhelp.txt'

	Write-Status '==> Verifying requested encoders, decoder, and Dolby Vision hooks'

	Invoke-MsysCommand -Command "'$(ConvertTo-BashLiteral (ConvertTo-MsysPath $ffmpeg))' -hide_banner -encoders > '$(ConvertTo-BashLiteral (ConvertTo-MsysPath $encoderList))' 2>&1" -Description 'Checking FFmpeg encoders'
	Invoke-MsysCommand -Command "'$(ConvertTo-BashLiteral (ConvertTo-MsysPath $ffmpeg))' -hide_banner -decoders > '$(ConvertTo-BashLiteral (ConvertTo-MsysPath $decoderList))' 2>&1" -Description 'Checking FFmpeg decoders'
	Invoke-MsysCommand -Command "'$(ConvertTo-BashLiteral (ConvertTo-MsysPath $ffmpeg))' -hide_banner -h encoder=libx265 > '$(ConvertTo-BashLiteral (ConvertTo-MsysPath $x265EncoderHelp))' 2>&1" -Description 'Checking FFmpeg x265 options'

	$x265StatusFile = Join-Path $script:Sources 'x265-fullhelp.exit'
	$x265HelpCommand = @'
status=0
__X265__ --fullhelp > __HELP__ 2>&1 || status=$?
printf '%s\n' "$status" > __STATUS__
if [[ "$status" -ne 0 && ! -s __HELP__ ]]; then
  echo "x265 --fullhelp exited with status $status and produced no help output." >&2
  exit "$status"
fi
'@
	$x265HelpCommand = $x265HelpCommand.Replace('__X265__', (ConvertTo-BashLiteral (ConvertTo-MsysPath $x265)))
	$x265HelpCommand = $x265HelpCommand.Replace('__HELP__', (ConvertTo-BashLiteral (ConvertTo-MsysPath $x265Help)))
	$x265HelpCommand = $x265HelpCommand.Replace('__STATUS__', (ConvertTo-BashLiteral (ConvertTo-MsysPath $x265StatusFile)))
	Invoke-MsysCommand -Command $x265HelpCommand -Description 'Checking x265 Dolby Vision options'
	if ([int](Get-Content -LiteralPath $x265StatusFile) -ne 0) {
		Write-Status 'x265 --fullhelp returned nonzero with captured output; validating the output.'
	}

	$encoders = Get-Content -LiteralPath $encoderList -Raw
	foreach ($encoder in @('libx264', 'libx265', 'libmp3lame', 'libopus', 'libaom-av1', 'libsvtav1', 'libvpx', 'libvpx-vp9')) {
		if ($encoders -notmatch "(?m)\s$([regex]::Escape($encoder))(\s|$)") {
			throw "Required FFmpeg encoder is missing: $encoder"
		}
	}
	$decoders = Get-Content -LiteralPath $decoderList -Raw
	if ($decoders -notmatch '(?m)\slibdav1d(\s|$)') { throw 'Required FFmpeg AV1 decoder is missing: libdav1d' }
	$x265Options = Get-Content -LiteralPath $x265Help -Raw
	foreach ($option in @('--dolby-vision-profile', '--dolby-vision-rpu')) {
		if ($x265Options -notmatch [regex]::Escape($option)) { throw "This x265 build does not expose $option." }
	}
	$ffmpegX265 = Get-Content -LiteralPath $x265EncoderHelp -Raw
	if ($ffmpegX265 -notmatch 'x265-params') { throw "FFmpeg's libx265 encoder does not expose x265 parameter forwarding." }
	foreach ($pixelFormat in @('yuv420p10le', 'yuv420p12le')) {
		if ($ffmpegX265 -notmatch [regex]::Escape($pixelFormat)) { throw "The FFmpeg libx265 encoder is missing $pixelFormat support." }
	}
	foreach ($file in @($ffmpeg, $ffprobe, $x264, $x265, $lame)) {
		if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { throw "Expected executable is missing: $file" }
	}
	Copy-RuntimeDependencies

	Write-Status "Build and verification completed. Binaries: $bin"
	Write-Status "Build log: $script:LogFile"
	if (Test-Path -LiteralPath (Join-Path $bin 'ffplay.exe')) {
		Write-Status 'Optional ffplay.exe is also available in the bin directory.'
	}
}

if ($Help) {
	Show-Usage
	exit 0
}

if ($args.Count -ne 0) {
	throw "Unsupported argument: $($args[0]). Use -Help for usage."
}

if ($env:OS -ne 'Windows_NT') {
	throw 'This PowerShell build script requires Windows.'
}
if ($script:Jobs -notmatch '^[1-9][0-9]*$') {
	throw 'BUILD_JOBS must be a positive integer.'
}

$logDirectory = Split-Path -Parent $script:LogFile
if (-not (Test-Path -LiteralPath $logDirectory)) { New-Item -ItemType Directory -Path $logDirectory -Force | Out-Null }
[IO.File]::WriteAllText($script:LogFile, '')
Write-Status "Build log: $script:LogFile"

try {
	Find-Msys2
	$script:PrefixMsys = ConvertTo-MsysPath $script:Prefix
	New-Item -ItemType Directory -Path $script:Prefix, $script:Sources -Force | Out-Null
	Install-BuildDependencies
	Build-Nasm
	Build-X264
	Build-X265
	Build-Lame
	Build-Opus
	Build-Libaom
	Build-Svtav1
	Build-Libvpx
	Build-Dav1d
	Build-Ffmpeg
	Verify-AndReport
}
catch {
	$message = "ERROR: $($_.Exception.Message)"
	Write-Host $message -ForegroundColor Red
	[IO.File]::AppendAllText($script:LogFile, $message + [Environment]::NewLine)
	Write-Host "Build stopped. See log: $script:LogFile" -ForegroundColor Red
	exit 1
}
