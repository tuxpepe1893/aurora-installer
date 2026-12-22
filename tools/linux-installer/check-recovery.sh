#!/bin/bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 The Aurora Silicon Contributors
# Read-only observation in Apple's paired power-button Recovery (Bash 3.2).
# Use the copy generated from authenticated media, never this source template.
set +x +v
exec 2>/dev/null
set -euo pipefail
export LC_ALL=C PATH=/usr/bin:/bin:/usr/sbin:/sbin

step='Use the generated checker with no arguments in Apple silicon Recovery Terminal.'
trap 'if [[ $? != 0 ]]; then printf "INCOMPLETE  %s\n" "$step"; fi' EXIT
[[ $# == 0 && $EUID == 0 && -d /System/Installation/CDIS ]]
[[ $(/usr/bin/uname -sm) == 'Darwin arm64' ]]
team='@AURORA_SIGNING_TEAM@'
[[ $team =~ ^[A-Z0-9]{10}$ && $team != UNSIGNED00 ]]

# Never print Apple tool output, volume names, account names or identifiers.
field() {
  local value
  value=$(printf '%s' "$1" | /usr/bin/plutil -extract "$2" raw -expect "${3:-string}" -o - -) || return 1
  printf '%s' "$value"
}

property() {
  local value
  value=$(/usr/bin/plutil -extract "$2" raw -expect "${3:-string}" -o - "$1") || return 1
  printf '%s' "$value"
}

uuid() {
  local value
  value=$(printf '%s' "$1" | /usr/bin/tr 'a-f' 'A-F') || return 1
  [[ $value =~ ^[A-F0-9]{8}-[A-F0-9]{4}-[A-F0-9]{4}-[A-F0-9]{4}-[A-F0-9]{12}$ &&
     $value != 00000000-0000-0000-0000-000000000000 ]] || return 1
  printf '%s' "$value"
}

# Recheck the same identity when resolving a filesystem path. Never mount it.
info() {
  local details
  details=$(/usr/sbin/diskutil info -plist "$1") || return 1
  [[ $(field "$details" Internal bool) == true &&
     $(field "$details" APFSContainerReference) == "$container" &&
     $(field "$details" APFSVolumeGroupID) == "$group" &&
     $(field "$details" VolumeUUID) == "$2" ]] || return 1
  printf '%s' "$details"
}

paired() {
  # Match EnrollmentGate's environment precedence and complete field values.
  /usr/bin/bputil -d -v "$group" | /usr/bin/awk '
    index($0, ":") {
      key = substr($0, 1, index($0, ":") - 1)
      value = substr($0, index($0, ":") + 1)
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", key)
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", value)
      if (key == "Current OS environment") {
        current++
        if (tolower(value) != "one true recoveryos") badCurrent++
      } else if (key == "OS Type") {
        older++
        if (tolower(value) != "one true recoveryos") badOlder++
      }
      if (value == "Paired") paired++
      if (value == "Unpaired" || value == "Not Paired") unpaired++
    }
    END { exit !((current ? !badCurrent : older && !badOlder) && paired && !unpaired) }'
}

step='Cannot identify one default internal Apple startup group.'
boot=$(/usr/sbin/bless --getBoot --plist)
default_volume=$(field "$boot" 'Boot Volume')
device=${default_volume#/dev/}
[[ $device =~ ^disk[0-9]+s[0-9]+$ ]]
selected=$(/usr/sbin/diskutil info -plist "$device")
[[ $(field "$selected" DeviceIdentifier) == "$device" && $(field "$selected" Internal bool) == true ]]
container=$(field "$selected" APFSContainerReference)
[[ $container =~ ^disk[0-9]+$ ]]
group=$(uuid "$(field "$selected" APFSVolumeGroupID)")
step='Use paired power-button Recovery for the default Linux installation.'
paired
printf '%s\n' 'OBSERVED  Paired power-button Recovery for the default startup group.'

step='Startup volume identities or roles are absent or ambiguous.'
tree=$(/usr/sbin/diskutil apfs list "$container" -plist)
[[ $(field "$tree" Containers array) == 1 &&
   $(field "$tree" Containers.0.ContainerReference) == "$container" ]]
count=$(field "$tree" Containers.0.Volumes array)
[[ $count =~ ^[1-9][0-9]?$ && $count -le 32 ]]
system='' data='' preboot='' recovery='' seen=' ' devices=' ' selected_id=''
for ((i=0; i<count; i++)); do
  prefix=Containers.0.Volumes.$i
  [[ $(field "$tree" "$prefix.Roles" array) == 1 ]]
  role=$(field "$tree" "$prefix.Roles.0")
  id=$(uuid "$(field "$tree" "$prefix.APFSVolumeUUID")")
  [[ $seen != *" $id "* ]]
  seen="$seen$id "
  slice=$(field "$tree" "$prefix.DeviceIdentifier")
  [[ $slice =~ ^disk[0-9]+s[0-9]+$ && ${slice%s*} == "$container" && $devices != *" $slice "* ]]
  devices="$devices$slice "
  if [[ $slice == "$device" ]]; then
    selected_id=$id
  fi
  case "$role" in
    System) [[ -z $system ]]; system=$id ;;
    Data) [[ -z $data ]]; data=$id ;;
    Preboot) [[ -z $preboot ]]; preboot=$id ;;
    Recovery) [[ -z $recovery ]]; recovery=$id ;;
    VM|Update) ;;
    *) exit 1 ;;
  esac
done
[[ -n $system && -n $data && -n $preboot && -n $recovery &&
   ( $selected_id == "$system" || $selected_id == "$data" ) &&
   $(field "$selected" VolumeUUID) == "$selected_id" ]]
sys=$(info "$system" "$system")
info "$data" "$data" >/dev/null
step='The selected startup System must already be mounted by Apple Recovery.'
root=$(field "$sys" MountPoint)
[[ $root =~ ^/Volumes/[^/]+$ && $root != /Volumes/. && $root != /Volumes/.. &&
   $root != *[[:cntrl:]]* && -d $root && ! -L $root ]]
mounted=$(info "$root" "$system")
volume=$(field "$sys" VolumeName)
[[ -n $volume && $volume != */* && $volume != *[[:cntrl:]]* &&
   $(field "$mounted" MountPoint) == "$root" && $(field "$mounted" VolumeName) == "$volume" ]]
printf '%s\n' 'OBSERVED  System, Data, Preboot and paired Recovery volume identities.'

step='Native Aurora Recovery is missing or incomplete. Keep the original startup installation.'
app="$root/Aurora Installer.app"
base="$root/Aurora/Recovery"
config="$base/InstallData/install-config.json"
receipt="$base/State/installation.json"
account="$base/account-target.json"
for path in "$root/Aurora" "$base" "$base/InstallData" "$base/State" "$app" "$app/Contents"; do
  [[ -d $path && ! -L $path ]]
done
for path in "$config" "$receipt" "$app/Contents/Info.plist" "$root/aura"; do
  [[ -f $path && -s $path && ! -L $path ]]
done
for path in "$root/.IAPhysicalMedia" "$root/System/Library/CoreServices/SystemVersion-disabled.plist" \
            "$base/State/installation.pending.json" "$base/State/app-update.pending.json" \
            "$app/Contents/Resources/install-config.json" "$app/Contents/Resources/AuraPayloads"; do
  [[ ! -e $path && ! -L $path ]]
done
[[ -x $root/aura ]]
step='Apple could not verify the app against the Developer ID in the signed distribution.'
requirement='anchor apple generic and identifier "org.aurorasilicon.recovery.recovery"'
requirement="$requirement and certificate 1[field.1.2.840.113635.100.6.2.6]"
requirement="$requirement and certificate leaf[field.1.2.840.113635.100.6.1.13]"
requirement="$requirement and certificate leaf[subject.OU] = \"$team\""
/usr/bin/codesign --verify --deep --strict --all-architectures "-R=$requirement" "$app" >/dev/null
plist="$app/Contents/Info.plist"
[[ $(property "$plist" CFBundleExecutable) == OmarchyRecovery &&
   $(property "$plist" CFBundleIdentifier) == org.aurorasilicon.recovery.recovery &&
   $(property "$plist" OmarchyRecoveryBuildMode) == recovery &&
   $(property "$plist" OmarchyRecoveryDataLayout) == external-install-data-v1 ]]
printf '%s\n' 'OBSERVED  Apple verified the installed Aurora Recovery app and matching Developer ID.'

step='The installed configuration and receipt must match this startup group.'
mode=$(property "$config" bootMode)
[[ ( $mode == macho-standard || $mode == raw ) &&
   $(property "$config" schema integer) == 2 && $(property "$config" volumeName) == "$volume" &&
   $(property "$config" systemUUID) == "$system" && $(property "$config" groupUUID) == "$group" &&
   $(property "$config" prebootUUID) == "$preboot" && $(property "$config" stage2Path) == m1n1/boot.bin &&
   $(property "$receipt" schema integer) == 1 && $(property "$receipt" status) == installed &&
   $(property "$receipt" mode) == "$mode" && $(property "$receipt" stage2Path) == m1n1/boot.bin ]]
# Older receipts omit these optional flags. An explicit flag must be a false boolean.
[[ $(/usr/bin/plutil -type status "$receipt") == string ]]
for flag in stage1CleanupPending recoveryAccountDeferred; do
  if /usr/bin/plutil -type "$flag" "$receipt" >/dev/null; then
    [[ $(property "$receipt" "$flag" bool) == false ]]
  fi
done
step='The native Recovery account must be finalized for this startup group.'
[[ -f $account && -s $account && ! -L $account &&
   $(property "$account" schema integer) == 1 && $(property "$account" phase) == finalized &&
   $(property "$account" target.volumeName) == "$volume" &&
   $(property "$account" target.systemUUID) == "$system" && $(property "$account" target.dataUUID) == "$data" &&
   $(property "$account" target.groupUUID) == "$group" && $(property "$account" target.prebootUUID) == "$preboot" ]]
owner=$(uuid "$(property "$account" generatedUID)")
name=$(property "$account" username)
[[ $name =~ ^[a-z][a-z0-9_-]{0,30}$ && $name != root && $name != daemon && $name != nobody ]]

step='Cannot confirm a unique local owner on the paired Data volume.'
users=$(/usr/sbin/diskutil apfs listUsers -plist "$data")
count=$(field "$users" Users array)
[[ $count =~ ^[1-9][0-9]?$ && $count -le 64 ]]
seen=' ' local_owner=no key_record=no
for ((i=0; i<count; i++)); do
  id=$(uuid "$(field "$users" "Users.$i.APFSCryptoUserUUID")")
  [[ $seen != *" $id "* ]]
  seen="$seen$id "
  kind=$(field "$users" "Users.$i.APFSCryptoUserType")
  [[ -n $kind ]]
  if [[ $id == "$owner" ]]; then
    [[ ( $kind == LocalOpenDirectory || $kind == 'Local Open Directory User' ) &&
       $(field "$users" "Users.$i.VolumeOwner" bool) == true ]]
    local_owner=yes
  else
    case "$kind" in
      PersonalRecovery|'Personal Recovery Key'|iCloudRecovery|'iCloud Recovery') key_record=yes ;;
    esac
  fi
done
[[ $local_owner == yes ]]
step='The selected startup group or paired Recovery changed during inspection.'
again=$(/usr/sbin/bless --getBoot --plist)
[[ $(field "$again" 'Boot Volume') == "$default_volume" ]]
info "$root" "$system" >/dev/null
paired
printf '%s\n' 'OBSERVED  Finalized account matches a local APFS Data volume owner.' \
  'UNTESTED  Data account record and agreement between Data and Preboot tokens.' \
  'UNTESTED  Owner login, app launch, independent Recovery, Fedora unlock and restore.' \
  'KEEP  All startup and Recovery volumes. This check cannot authorize migration or policy changes.'
step='No recognized FileVault recovery-key record on the startup Data volume.'
[[ $key_record == yes ]]
printf '%s\n' 'OBSERVED  A separate FileVault recovery-key record exists. Key usability is untested.'
