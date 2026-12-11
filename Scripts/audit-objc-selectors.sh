#!/bin/zsh
# audit-objc-selectors.sh <products folder> [--baseline <products folder>]
# Audits Apelin ObjC selectors against a Catalyst probe and UIResponder.h. Exit: 0 clean, 1 findings, 2 error.
set -euo pipefail
scripts=${0:A:h}; root=${scripts:h}
products=${1:?usage: audit-objc-selectors.sh <products folder> [--baseline <products folder>]}; products=${products:A}; shift
baseline=()
if (( $# )); then
  [[ $1 == --baseline && -n ${2:-} ]] || { print -u2 "usage: audit-objc-selectors.sh <products folder> [--baseline <products folder>]"; exit 2; }
  baseline=(--baseline-dir ${2:A})
fi

binaries=()
for bundle in $products/*.app(N/) $products/*.app/PlugIns/*.appex(N/); do
  exe=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' $bundle/Info.plist 2>/dev/null) && binaries+=($bundle/$exe) || true
done
for cand in $products/apelind(N.) $products/apelin-*(N.); do
  [[ $cand != *.* && $(file -b $cand) == *Mach-O*executable* ]] && binaries+=($cand)
done
(( ${#binaries} )) || { print -u2 "error: no Apelin executables under $products"; exit 2; }

developer=${IOS_DEVELOPER_DIR:-}
[[ -z $developer && -d $HOME/Applications/Xcode_27.0-sdk27.1.app ]] && developer=$HOME/Applications/Xcode_27.0-sdk27.1.app/Contents/Developer
ios_sdk=$(DEVELOPER_DIR=${developer:-$(xcode-select -p)} xcrun --sdk iphoneos --show-sdk-path)
responder_header=$ios_sdk/System/Library/Frameworks/UIKit.framework/Headers/UIResponder.h
[[ -f $responder_header ]] || { print -u2 "error: no UIResponder.h in $ios_sdk"; exit 2; }

work=$(mktemp -d /private/tmp/apelin-objc-audit.XXXXXX)
trap 'rm -rf -- "${work:?}"' EXIT

mac_sdk=$(xcrun --sdk macosx --show-sdk-path)
catalyst=$mac_sdk/System/iOSSupport/System/Library/Frameworks
frameworks=(Foundation UIKit QuartzCore QuickLook WebKit SafariServices PhotosUI AVKit UserNotifications)
framework_flags=(); for fw in $frameworks; do framework_flags+=(-framework $fw); done
xcrun --sdk macosx clang -target arm64-apple-ios18.0-macabi -isysroot $mac_sdk \
  -iframework $catalyst -F $catalyst -fobjc-arc $framework_flags \
  $scripts/audit-objc-selectors-probe.m -o $work/probe

python3 -I -B $scripts/audit-objc-selectors.py externals $binaries > $work/externals
libraries=(${(f)"$(for b in $binaries; do otool -L $b | tail -n +2 | awk '{print $1}'; done | grep -E '^/(System|usr/lib)/' | sort -u)"})
$work/probe ${libraries/#/+} ${(f)"$(cat "$work/externals")"} > $work/apple
if grep -q '^MISSING' $work/apple; then
  print -u2 "error: probe missed $(grep '^MISSING' $work/apple | cut -f2 | tr '\n' ' ')— add its framework to \`frameworks\` in $0"
  exit 2
fi
print "Apple classes probed: $(grep -c '^S' $work/apple), selectors: $(grep -cE '^(I|C)	' $work/apple), libraries loaded: $(( ${#libraries} - $(grep -c '^UNLOADED' $work/apple) )) of ${#libraries}"

python3 -I -B $scripts/audit-objc-selectors.py audit --probe $work/apple --responder-header $responder_header \
  --source-root $root --products $products $baseline $binaries
