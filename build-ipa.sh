#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")"
xcodebuild -project PhoneSpeakerReceiver.xcodeproj -scheme PhoneSpeakerReceiver -configuration Release -sdk iphoneos -destination 'generic/platform=iOS' -derivedDataPath build CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" build

rm -rf build/ipa
rm -f PhoneSpeakerReceiver.ipa
mkdir -p build/ipa/Payload
ditto build/Build/Products/Release-iphoneos/PhoneSpeakerReceiver.app build/ipa/Payload/PhoneSpeakerReceiver.app
(
    cd build/ipa
    zip -qry ../../PhoneSpeakerReceiver.ipa Payload
)
printf 'IPA: %s/PhoneSpeakerReceiver.ipa\n' "$PWD"
