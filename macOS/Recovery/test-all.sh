#!/bin/bash
# Pure Recovery fixtures; never enroll a boot object or change a live account.
set -euo pipefail
cd "$(dirname "$0")"
[[ $(uname -s) == Darwin ]] || { echo 'Recovery Swift/AppKit checks require macOS' >&2; exit 1; }
out="${1:?test output directory}"
mkdir -p "$out"
xcrun clang -Wall -Wextra -Werror Tests/AuthorizationCheck.c -o "$out/authorization-check"
"$out/authorization-check"
compile_run() {
  local name=$1
  shift
  xcrun swiftc "$@" -o "$out/$name"
  "$out/$name"
}
compile_run enrollment Sources/EnrollmentGate.swift Tests/EnrollmentGateCheck.swift
compile_run digest Sources/Account/RecoveryDigest.swift Tests/RecoveryDigestCheck.swift
compile_run owner Sources/RecoveryOwner.swift Tests/RecoveryOwnerCheck.swift
compile_run bootstrap-owner Sources/RecoveryOwner.swift Tests/BootstrapOwnerCheck.swift
compile_run boot-selection Sources/Account/AuraStage1.swift Sources/BootSelection.swift Tests/BootSelectionCheck.swift
compile_run macho-boot-object Sources/Account/AuraStage1.swift Tests/MachOBootObjectCheck.swift
compile_run stage1-keys Sources/Account/AuraStage1.swift Sources/Account/Ed25519.swift Sources/Account/StartupKeys.swift Tests/Stage1KeysCheck.swift
compile_run stage1-reenrollment Sources/Account/AuraStage1.swift Sources/Account/RecoveryDigest.swift Sources/BootSelection.swift Sources/Stage1Reenrollment.swift Tests/Stage1ReenrollmentCheck.swift
xcrun swiftc Sources/Account/AuraStage1.swift Tools/ExecuteWindowTool.swift -o "$out/aura-execute-window"
"$out/aura-execute-window" --help >/dev/null
compile_run installer-log Sources/InstallerLog.swift Tests/InstallerLogCheck.swift
compile_run command-log Sources/InstallerLog.swift Tests/CommandLogCheck.swift
compile_run log-view Sources/Design/AuroraDesign.swift Sources/Design/AuroraStyle.swift Sources/InstallerTheme.swift Sources/LogTextView.swift Tests/LogTextViewCheck.swift
compile_run sheet-presenter Sources/SheetPresenter.swift Tests/SheetPresenterCheck.swift
compile_run primary-action Sources/RecoveryPrimaryAction.swift Sources/RecoveryAccountForm.swift Tests/RecoveryPrimaryActionCheck.swift
compile_run busy-action Sources/Design/AuroraDesign.swift Sources/Design/AuroraStyle.swift Sources/InstallerTheme.swift Sources/RecoveryTheme.swift Sources/RecoveryPrimaryAction.swift Sources/RecoveryBusyAction.swift Sources/RecoverySheet.swift Tests/RecoveryBusyActionCheck.swift
compile_run log-menu Sources/RecoveryLogMenu.swift Tests/RecoveryLogMenuCheck.swift
compile_run configuration Sources/RecoveryOwner.swift Sources/Account/AuraStage1.swift Sources/Account/Ed25519.swift Sources/Account/StartupKeys.swift Sources/BootSelection.swift Sources/InstallBootMode.swift Sources/InstallConfiguration.swift Tests/InstallConfigurationCheck.swift
compile_run file-transaction Sources/Account/RecoveryDigest.swift Sources/Account/RecoveryFileTransaction.swift Tests/RecoveryFileTransactionCheck.swift
compile_run installation-journal Sources/RecoveryInstallationJournal.swift Tests/RecoveryInstallationJournalCheck.swift
compile_run account-restart Sources/RecoveryAccountRestart.swift Tests/RecoveryAccountRestartCheck.swift
compile_run account-finish Sources/Account/RecoveryAccountFinish.swift Tests/RecoveryAccountFinishCheck.swift
compile_run stage2-check Sources/RecoveryStage2Check.swift Tests/RecoveryStage2CheckRun.swift
compile_run directory-swap Sources/Account/RecoveryDigest.swift Sources/Account/RecoveryFileTransaction.swift Sources/RecoveryDirectorySwap.swift Tests/RecoveryDirectorySwapCheck.swift
compile_run baseline Sources/Account/RecoveryDigest.swift Sources/RecoveryBaseline.swift Tests/RecoveryBaselineCheck.swift
compile_run macos-removal Sources/InstallBootMode.swift Sources/MacOSRemovalFeature.swift Sources/MacOSRemoval.swift Tests/MacOSRemovalCheck.swift
compile_run restore-image-key -parse-as-library Sources/RestoreImageKey.swift Sources/RestoreImageKeyAgreement.swift Tests/RestoreImageKeyCheck.swift
compile_run restore-image-key-cryptokit -parse-as-library Sources/RestoreImageKey.swift Sources/RestoreImageKeyAgreement.swift Tests/RestoreImageKeyCryptoKitCheck.swift
compile_run restore-image-member -parse-as-library Sources/RestoreImageMember.swift Tests/RestoreImageMemberCheck.swift
compile_run restore-image-stub-plan -parse-as-library Sources/Account/RecoveryDigest.swift Sources/RestoreImageMember.swift Sources/RestoreImageDirectory.swift Sources/RestoreImageStubPlan.swift Tests/RestoreImageStubPlanCheck.swift
# LZFSE from libcompression through the app's own C module (Compression/), as the app links
# it, built for the app's oldest recoveryOS (Package.swift: macOS 13) like the checks below.
xcrun clang -target "$(uname -m)-apple-macos13.0" -c -Wall -Wextra -Werror -I Compression/include Compression/RecoveryCompression.c -o "$out/recovery-compression.o"
./Tools/require-macos13.sh "$out/recovery-compression.o"
archive=(-parse-as-library -I Compression/include Sources/Account/RecoveryDigest.swift Sources/RestoreImageKey.swift Sources/RestoreImageKeyAgreement.swift Sources/RestoreImageMember.swift Sources/RestoreImageDirectory.swift Sources/RestoreImageStream.swift Sources/RestoreImageArchive.swift Sources/RestoreImageResourceFork.swift Sources/RestoreImageStubPlan.swift Sources/RestoreImageStubFiles.swift "$out/recovery-compression.o" -lcompression)
# For the app's oldest recoveryOS (macOS 13), so an API it lacks fails the build.
compile_run restore-image-archive -target "$(uname -m)-apple-macos13.0" "${archive[@]}" Tests/RestoreImageArchiveCheck.swift
compile_run restore-image-stub-files -target "$(uname -m)-apple-macos13.0" "${archive[@]}" Tests/RestoreImageStubFilesCheck.swift
./Tools/require-macos13.sh "$out/restore-image-archive" "$out/restore-image-stub-files"
# Built for the app's oldest recoveryOS (Package.swift: macOS 13) so the same
# binary can be run there by hand; CI keeps it with the Recovery evidence.
xcrun swiftc -target "$(uname -m)-apple-macos13.0" -parse-as-library Sources/RestoreImageKey.swift Sources/RestoreImageKeyAgreement.swift Sources/RestoreImageMember.swift Tools/RestoreImageKeyTool.swift -o "$out/aurora-restore-key"
Tests/RestoreImageKeyTool.sh "$out/aurora-restore-key"
compile_run fresh-whole-disk Sources/InstallBootMode.swift Sources/MacOSRemovalFeature.swift Sources/MacOSRemoval.swift Sources/FreshWholeDisk.swift Tests/FreshWholeDiskCheck.swift
compile_run fresh-whole-disk-gate Sources/InstallBootMode.swift Sources/MacOSRemovalFeature.swift Sources/MacOSRemoval.swift Sources/FreshWholeDisk.swift Sources/EnrollmentGate.swift Sources/FreshWholeDiskInstall.swift Tests/FreshWholeDiskGateCheck.swift
compile_run fresh-first-owner Sources/InstallBootMode.swift Sources/MacOSRemovalFeature.swift Sources/MacOSRemoval.swift Sources/FreshWholeDisk.swift Sources/FreshStartupContainer.swift Sources/FreshFirstOwner.swift Tests/FreshFirstOwnerCheck.swift
compile_run fresh-payload-check -target "$(uname -m)-apple-macos13.0" -parse-as-library -I Compression/include \
  Sources/InstallBootMode.swift Sources/MacOSRemovalFeature.swift Sources/MacOSRemoval.swift \
  Sources/FreshWholeDisk.swift Sources/EnrollmentGate.swift Sources/FreshWholeDiskInstall.swift \
  Sources/FreshStartupContainer.swift Sources/FreshStartupFiles.swift Sources/RestoreImageSource.swift \
  Sources/FreshStartupInstall.swift Sources/FreshFirstOwner.swift \
  Sources/Account/RecoveryDigest.swift Sources/Account/AuraStage1.swift Sources/RestoreImageKey.swift \
  Sources/RestoreImageKeyAgreement.swift Sources/RestoreImageMember.swift \
  Sources/RestoreImageDirectory.swift Sources/RestoreImageStream.swift Sources/RestoreImageArchive.swift \
  Sources/RestoreImageResourceFork.swift Sources/RestoreImageStubPlan.swift \
  Sources/RestoreImageStubFiles.swift Sources/FreshPayload.swift Sources/FreshPayloadInstall.swift \
  Tests/FreshPayloadCheck.swift "$out/recovery-compression.o" -lcompression
compile_run fresh-startup -target "$(uname -m)-apple-macos13.0" -parse-as-library -I Compression/include \
  Sources/InstallBootMode.swift Sources/MacOSRemovalFeature.swift Sources/MacOSRemoval.swift Sources/FreshWholeDisk.swift Sources/FreshStartupContainer.swift \
  Sources/FreshStartupFiles.swift Sources/Account/RecoveryDigest.swift Sources/RestoreImageKey.swift \
  Sources/RestoreImageKeyAgreement.swift Sources/RestoreImageMember.swift \
  Sources/RestoreImageDirectory.swift Sources/RestoreImageStream.swift Sources/RestoreImageArchive.swift \
  Sources/RestoreImageResourceFork.swift Sources/RestoreImageStubPlan.swift Sources/RestoreImageStubFiles.swift \
  Tests/FreshStartupCheck.swift "$out/recovery-compression.o" -lcompression
# The fresh whole-disk stages, each for the app's oldest recoveryOS (macOS 13)
# from the sources its Linux test build links (tools/whole-disk/fresh-test.sh).
fresh=(-target "$(uname -m)-apple-macos13.0" -parse-as-library -I Compression/include
  Sources/InstallBootMode.swift Sources/MacOSRemovalFeature.swift Sources/MacOSRemoval.swift Sources/EnrollmentGate.swift Sources/FreshWholeDisk.swift
  Sources/FreshWholeDiskInstall.swift Sources/FreshStartupContainer.swift Sources/FreshStartupFiles.swift
  Sources/RestoreImageSource.swift Sources/FreshStartupInstall.swift Sources/FreshFirstOwner.swift
  Sources/Account/RecoveryDigest.swift Sources/RestoreImageKey.swift
  Sources/RestoreImageKeyAgreement.swift Sources/RestoreImageMember.swift
  Sources/RestoreImageDirectory.swift Sources/RestoreImageStream.swift Sources/RestoreImageArchive.swift
  Sources/RestoreImageResourceFork.swift Sources/RestoreImageStubPlan.swift Sources/RestoreImageStubFiles.swift
  "$out/recovery-compression.o" -lcompression)
fresh_payload=("${fresh[@]}" Sources/Account/AuraStage1.swift Sources/FreshPayload.swift
  Sources/FreshPayloadInstall.swift)
xcrun swiftc "${fresh[@]}" Tools/FreshStartupTool.swift -o "$out/aurora-fresh-startup"
rc=0; "$out/aurora-fresh-startup" 2>/dev/null || rc=$?; [[ $rc == 64 ]]
# The disk stage checks the later stages' inputs before it deletes macOS, so it links them.
xcrun swiftc "${fresh_payload[@]}" Sources/FreshHardware.swift Sources/FreshPreflight.swift \
  Tools/FreshWholeDiskInstallTool.swift -o "$out/aurora-fresh-install"
rc=0; "$out/aurora-fresh-install" 2>/dev/null || rc=$?; [[ $rc == 64 ]]
xcrun swiftc "${fresh_payload[@]}" Sources/FreshHardware.swift Tools/FreshPayloadTool.swift -o "$out/aurora-fresh-payload"
rc=0; "$out/aurora-fresh-payload" 2>/dev/null || rc=$?; [[ $rc == 64 ]]
./Tools/require-macos13.sh "$out/fresh-startup" "$out/aurora-fresh-startup" \
  "$out/aurora-fresh-install" "$out/aurora-fresh-payload"
compile_run timing Sources/RecoveryTiming.swift Tests/RecoveryTimingCheck.swift
