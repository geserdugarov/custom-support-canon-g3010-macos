.PHONY: build test lint check thread-test image-capture-test preview native package

build:
	/usr/bin/swift build -c release -Xswiftc -warnings-as-errors

test:
	/usr/bin/swift test -Xswiftc -warnings-as-errors

thread-test:
	/usr/bin/swift test --sanitize=thread --scratch-path .build/thread-check -Xswiftc -warnings-as-errors

check: test lint

lint:
	/usr/bin/xcrun swift-format lint --strict -r Sources Tests tools/Icon.swift
	/usr/bin/plutil -lint tools/*.plist
	/bin/zsh -fn tools/build.zsh
	/bin/zsh -fn tools/package.zsh

image-capture-test:
	/usr/bin/swift test -Xswiftc -warnings-as-errors -Xswiftc -DIMAGE_CAPTURE_TEST --filter ImageCaptureTests

preview:
	/usr/bin/swift build -Xswiftc -warnings-as-errors -Xswiftc -DAPP_PREVIEW
	.build/debug/G3010App

native:
	./tools/build.zsh

package: native
	./tools/package.zsh
