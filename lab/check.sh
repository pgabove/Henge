#!/bin/bash
# Lab: the Swift files that use the disk, checked by the compiler (no app is built); the C tests; the storage tests.
cd "$(dirname "$0")/.."; exec 2>&1; xcodebuild -version | tr '\n' ' '; echo; S=$(xcrun --sdk iphoneos --show-sdk-path); F=; case $S in *iPhoneOS26*) F="-D IDREAM_IOS26_SDK";; esac
for f in $(grep -rl 'import StosSign' ios/Henge --include='*.swift'); do sed -i '' '/^import StosSign/d' $f; done
xcrun --sdk iphoneos clang -arch arm64 -miphoneos-version-min=17.0 -isysroot $S -std=c11 -Wall -Wextra -Icore -Ihost -Idevices -Iios/Henge/Native -fsyntax-only ios/Henge/Native/henge-vm.c host/apfs_add.c 2>&1 | grep -c 'error:\|apfs_add.*warning'
xcrun --sdk iphoneos swiftc -typecheck -swift-version 5 -target arm64-apple-ios17.0 -sdk $S $F -import-objc-header ios/Henge/HengeBridge.h -I core -I host -I devices -Xcc -Icore -Xcc -Ihost -Xcc -Idevices $(find ios/Henge -name '*.swift') ios/HengeJITHelper/HengeJITMessages.swift > /tmp/tc 2>&1
grep -c "error:" /tmp/tc; grep "error:" /tmp/tc | sort -u | sed 's/.*ios.Henge/Henge/' | cut -c1-140 | head -30; echo "in the files changed here:"; grep "error:" /tmp/tc | grep "Machines.swift\|MacSetup.swift\|MachineStorageSafety.swift\|Installer.swift" | sort -u | head
make test-apfs-add | tail -4; make build/test_machine_storage_safety >/dev/null 2>&1; build/test_machine_storage_safety | tail -2
