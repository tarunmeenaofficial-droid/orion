# Maintenance

* **Versions:** pinned in `third_party/VERSIONS.txt` and `ios/project.yml` (swift-opus revision).
* **Update mbedTLS** (security fixes, stay on 3.6 LTS): replace `third_party/mbedtls/{include,library}` from the
  new tag, run `tests/` (Linux + ASan), rebuild the agent.
* **Update moonlight-common-c:** replace `third_party/moonlight-common-c/{src,enet,nanors}` (with submodules),
  run `tests/ios_native_tests`, then the iOS workflow. Check `Limelight.h` for API changes used in
  `ios/Orion/Native/orion_stream.c` and `Stream/InputSender.swift`.
* **Sunshine API changes:** the agent uses `/api/pin` (GET pending + POST with `pairing_id`, legacy fallback),
  `/api/csrf-token`, `/api/clients/list|unpair`, `/api/config`. See `windows/agent/src/win/sunshine_win.cpp`.
* **Protocol changes:** bump `kProtocolVersion` (agent) and `"v"` (iOS) together; update `docs/PROTOCOL.md`.
* **Release:** tag → Actions builds `Orion-Windows.zip` and `Orion-unsigned.ipa`. Re-run `install.ps1` to update
  the PC (keeps pairing); re-sideload the IPA (keeps Keychain pairing if the bundle ID stays `app.orion.remote`).
* **Logs:** PC `%LOCALAPPDATA%\Orion\agent.log` (rotates at 5 MB). Never log PINs, keys or pairing codes.
