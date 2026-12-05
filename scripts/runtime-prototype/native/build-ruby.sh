#!/bin/bash
# Developer build inputs. The installed native app runs from its signed contents.
set -euo pipefail
if [[ $# != 3 ]]; then echo "usage: $0 EMPTY_BUILD_DIR SOURCE_ARCHIVES LOCKED_GEM_CACHE" >&2; exit 2; fi
root=$(cd "$(dirname "$0")/../../.." && pwd)
archives=$(cd "$2" && pwd)
cache=$(cd "$3" && pwd)
mkdir "$1"
stage=$(cd "$1" && pwd)
case "$stage" in *" "*) echo "The upstream compiler build directory must have no spaces." >&2; exit 2;; esac
cd "$stage"
verify() {
  local actual
  actual=$(shasum -a 256 <"$1" | cut -d' ' -f1)
  if [[ "$actual" != "$2" ]]; then echo "Source digest mismatch for $(basename "$1")" >&2; exit 1; fi
}
# Copy and verify the bytes that will be extracted.
cp "$archives/ruby-4.0.10.tar.xz" "$archives/openssl-3.6.5.tar.gz" "$archives/libyaml-0.2.5.tar.gz" .
verify ruby-4.0.10.tar.xz 1537f7a6003c436546ecab6b48b6e7725a9af2328f45a8af7f42f41c5df90ab8
verify openssl-3.6.5.tar.gz a2157c2830efdec3788939b00c9b0638306d3f0bbb76dc4832ee503bb397df98
verify libyaml-0.2.5.tar.gz fa240dbf262be053f3898006d502d514936c818e422afdcf33921c63bed9bf2e
tar -xJf ruby-4.0.10.tar.xz
tar -xzf openssl-3.6.5.tar.gz
tar -xzf libyaml-0.2.5.tar.gz
pkg_config=$(command -v pkg-config)
export PATH=/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C MACOSX_DEPLOYMENT_TARGET=14.0
export PKG_CONFIG="$pkg_config" PKG_CONFIG_LIBDIR="$stage/deps/lib/pkgconfig"
mkdir -p deps/{include,lib/pkgconfig} yaml-objects home gem-install/vendor/cache notices
(
  cd openssl-3.6.5
  ./Configure darwin64-arm64-cc no-shared no-tests no-apps no-docs no-module \
    --prefix="$stage/deps" --openssldir=/etc/ssl -mmacosx-version-min=14.0 -O2
  make -j6 build_libs
  make install_dev
)
for part in api reader scanner parser loader writer emitter dumper; do
  clang -target arm64-apple-macos14.0 -O2 -fPIC -Ilibyaml-0.2.5/include \
    -DYAML_VERSION_MAJOR=0 -DYAML_VERSION_MINOR=2 -DYAML_VERSION_PATCH=5 '-DYAML_VERSION_STRING="0.2.5"' \
    -c "libyaml-0.2.5/src/$part.c" -o "yaml-objects/$part.o"
done
ar rcs deps/lib/libyaml.a yaml-objects/*.o
cp libyaml-0.2.5/include/yaml.h deps/include
sed -e "s|@prefix@|$stage/deps|g" -e "s|@libdir@|$stage/deps/lib|g" \
  -e "s|@includedir@|$stage/deps/include|g" -e "s|@exec_prefix@|$stage/deps|g" \
  -e 's|@PACKAGE_VERSION@|0.2.5|g' libyaml-0.2.5/yaml-0.1.pc.in > deps/lib/pkgconfig/yaml-0.1.pc
(
  cd ruby-4.0.10
  CC=/usr/bin/clang CFLAGS='-O2 -mmacosx-version-min=14.0' \
    LDFLAGS="-mmacosx-version-min=14.0 -Wl,-headerpad_max_install_names -L$stage/deps/lib" \
    CPPFLAGS="-I$stage/deps/include" ./configure --prefix=/leverage-native/ruby --enable-load-relative \
    --enable-shared --disable-install-doc --disable-yjit --disable-zjit --without-gmp \
    --with-openssl-dir="$stage/deps" --with-libyaml-dir="$stage/deps" --with-out-ext=debug,gdbm,readline
  make -j8
  make install DESTDIR="$stage/ruby"
)
cp "$root/api/Gemfile" "$root/api/Gemfile.lock" gem-install
cp "$cache/"*.gem gem-install/vendor/cache
(
  cd gem-install
  export PATH="$stage/ruby/bin:$PATH" HOME="$stage/home" BUNDLE_APP_CONFIG="$stage/home/config"
  export BUNDLE_USER_HOME="$stage/home" BUNDLE_PATH="$stage/gems" BUNDLE_FROZEN=true BUNDLE_WITHOUT=development:test BUNDLE_JOBS=4
  CPPFLAGS="-I$stage/deps/include" LDFLAGS="-L$stage/deps/lib -mmacosx-version-min=14.0" \
    BUNDLE_BUILD__PUMA="--with-openssl-dir=$stage/deps" BUNDLE_BUILD__PSYCH="--with-libyaml-dir=$stage/deps" \
    "$stage/ruby/bin/ruby" "$stage/ruby/bin/bundle" install --local
)
for f in COPYING BSDL LEGAL; do cp "ruby-4.0.10/$f" "notices/Ruby-$f"; done
cp openssl-3.6.5/LICENSE.txt notices/OpenSSL-LICENSE.txt
cp libyaml-0.2.5/License notices/LibYAML-License

# The locked pg Darwin binary contains libpq 18.6, OpenSSL 3.6.5 and MIT
# Kerberos 1.22.2. Preserve their upstream notices in the signed payload.
curl -fsSL https://raw.githubusercontent.com/krb5/krb5/krb5-1.22.2-final/NOTICE -o notices/krb5-NOTICE
verify notices/krb5-NOTICE d37fcb886de2ad1c602f61c99c6893bcbd9a1949f54d9a6bb40d191204eb605e
curl -fsSL https://raw.githubusercontent.com/postgres/postgres/REL_18_6/COPYRIGHT -o notices/postgresql18-COPYRIGHT
verify notices/postgresql18-COPYRIGHT 3d6af92ff8a4c2cdf69afb1cf44edea727922f5cd0cf8b5f72b11cdecac8fdfd
