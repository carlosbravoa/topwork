#!/bin/sh
# Installs the WirePlumber rules for the virtio sound card of Apple's Virtualization
# framework. Run as root: by install-base.sh, and by install.sh through sudo.
#
# The card has playback and capture on separate PCM devices (hw:0,0 and hw:0,1). The
# standard profiles look at device 0 only and find no microphone; "Pro Audio" exposes both.
# "Pro Audio" places both devices in one group, so the capture device ran whenever sound was
# played and was the clock of the group: about 10 dropouts a second on playback, heard as
# broken sound, and video in step with the sound stuttered. The rules give each device its
# own group and the buffer sizes PipeWire uses in virtual machines (it does not recognise
# this hypervisor as one).
set -eu
changed=0
put() {
    mkdir -p "$(dirname "$1")"
    cat > "$1.new"
    if cmp -s "$1.new" "$1"; then rm "$1.new"; else mv "$1.new" "$1"; changed=1; fi
}

# WirePlumber 0.5 (Ubuntu 26.04).
put /etc/wireplumber/wireplumber.conf.d/51-topwork-audio.conf <<'CONF'
monitor.alsa.rules = [
  {
    matches = [ { device.nick = "VirtIO SoundCard" } ]
    actions = { update-props = { device.profile = "pro-audio" } }
  }
  {
    matches = [ { node.name = "~alsa_output.pci.*" } ]
    actions = { update-props = {
      api.alsa.period-size = 1024, api.alsa.headroom = 2048,
      node.group = "topwork-playback", priority.driver = 2500
    } }
  }
  {
    matches = [ { node.name = "~alsa_input.pci.*" } ]
    actions = { update-props = {
      api.alsa.period-size = 1024, api.alsa.headroom = 2048,
      node.group = "topwork-capture", priority.driver = 100
    } }
  }
]
CONF

# WirePlumber 0.4 (Ubuntu 24.04).
put /etc/wireplumber/main.lua.d/51-topwork-audio.lua <<'LUA'
table.insert(alsa_monitor.rules, {
  matches = { { { "device.nick", "equals", "VirtIO SoundCard" } } },
  apply_properties = { ["device.profile"] = "pro-audio" },
})
table.insert(alsa_monitor.rules, {
  matches = { { { "node.name", "matches", "alsa_output.pci*" } } },
  apply_properties = {
    ["api.alsa.period-size"] = 1024, ["api.alsa.headroom"] = 2048,
    ["node.group"] = "topwork-playback", ["priority.driver"] = 2500,
  },
})
table.insert(alsa_monitor.rules, {
  matches = { { { "node.name", "matches", "alsa_input.pci*" } } },
  apply_properties = {
    ["api.alsa.period-size"] = 1024, ["api.alsa.headroom"] = 2048,
    ["node.group"] = "topwork-capture", ["priority.driver"] = 100,
  },
})
LUA

if [ "$changed" = 1 ]; then
    for user in $(loginctl list-users --no-legend 2>/dev/null | awk '$1 >= 1000 {print $2}'); do
        systemctl --user -M "$user@" try-restart wireplumber.service || true
    done
fi
