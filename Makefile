.PHONY: build test check image-capture-test native package

build:
	/usr/bin/swift build -c release -Xswiftc -warnings-as-errors

test:
	/usr/bin/swift test -Xswiftc -warnings-as-errors

check: test
	/usr/bin/xcrun swift-format lint --strict -r Sources Tests
	/bin/zsh -fn tools/build.zsh
	/bin/zsh -fn tools/package.zsh

image-capture-test:
	/usr/bin/swift test -Xswiftc -warnings-as-errors -Xswiftc -DIMAGE_CAPTURE_TEST --filter ImageCaptureTests

native:
	./tools/build.zsh

package: native
	./tools/package.zsh
