#!/bin/bash
# Lab: the Swift files that use the disk, checked by the compiler (no app is built); the C tests; the storage tests.
cd "$(dirname "$0")/.."; exec 2>&1; xcodebuild -version | tr '\n' ' '; echo; S=$(xcrun --sdk iphoneos --show-sdk-path); F=; case $S in *iPhoneOS26*) F="-D IDREAM_IOS26_SDK";; esac
xcrun --sdk iphoneos swiftc -typecheck -swift-version 5 -target arm64-apple-ios17.0 -sdk $S $F -import-objc-header ios/Henge/HengeBridge.h -I core -I host -I devices -Xcc -Icore -Xcc -Ihost -Xcc -Idevices $(find ios/Henge -name '*.swift') ios/HengeJITHelper/HengeJITMessages.swift > /tmp/tc 2>&1
grep -c "error:" /tmp/tc; grep "error:" /tmp/tc | sort -u | head -20; echo "in the files changed here:"; grep "error:" /tmp/tc | grep "Machines.swift\|MacSetup.swift\|MachineStorageSafety.swift\|Installer.swift" | sort -u | head
make test-apfs-add | tail -4; make test-storage-safety 2>&1 | tail -4
