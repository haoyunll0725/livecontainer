#!/bin/bash
# Build standalone LiveContainer IPA (no built-in SideStore)

mv "$archive_path.xcarchive/Products/Applications" Payload
zip -r "$scheme.ipa" "Payload" -x "._*" -x ".DS_Store" -x "__MACOSX"
