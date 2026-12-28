#!/bin/zsh
# Build output -> /Applications/$NAME.app with its own name + bundle ID, so it sits
# next to official Ghostty instead of pretending to be it.
#   zig build -Doptimize=ReleaseFast && wildbeles/install.sh
set -euo pipefail
NAME=Beles
BUNDLE_ID=com.wildbeles.beles
SRC=${0:A:h:h}/zig-out/Ghostty.app
DST=/Applications/$NAME.app
PB=/usr/libexec/PlistBuddy

[[ -d $SRC ]] || { print "no build at $SRC — run: zig build -Doptimize=ReleaseFast"; exit 1; }
TMP=$(mktemp -d)/$NAME.app
ditto $SRC $TMP
for k in CFBundleName CFBundleDisplayName; do
  $PB -c "Set :$k $NAME" $TMP/Contents/Info.plist 2>/dev/null || $PB -c "Add :$k string $NAME" $TMP/Contents/Info.plist
done
$PB -c "Set :CFBundleIdentifier $BUNDLE_ID" $TMP/Contents/Info.plist
codesign --force --deep -s - $TMP
rm -rf $DST && mv $TMP $DST
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f $DST
print "installed $DST ($BUNDLE_ID)"
