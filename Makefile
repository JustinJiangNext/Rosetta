APP = Rosetta.app/Contents
CORE = Sources/Format.swift Sources/Media.swift Sources/Conversion.swift
UI = Sources/Rosetta.swift Sources/Tessellation.swift
SWIFTC = swiftc -swift-version 6 -target $(shell uname -m)-apple-macosx14.0 -module-cache-path "$(CURDIR)/.build/ModuleCache"

.PHONY: app test
app: $(APP)/MacOS/Rosetta

$(APP)/MacOS/Rosetta: $(CORE) $(UI) Assets/Rosetta.icns Info.plist Makefile
	mkdir -p $(APP)/MacOS $(APP)/Resources .build
	cp Info.plist $(APP)/
	cp Assets/Rosetta.icns $(APP)/Resources/
	$(SWIFTC) -O $(CORE) $(UI) -o $@
	codesign --force --sign - Rosetta.app

test: .build/test
	.build/test

.build/test: $(CORE) Tests/Test.swift Makefile
	mkdir -p .build
	$(SWIFTC) $(CORE) Tests/Test.swift -o $@
